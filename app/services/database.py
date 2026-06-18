import pyodbc
import logging
from app.config import Config

logger = logging.getLogger(__name__)

_DRIVER_OPTIONS = (
    "ODBC Driver 18 for SQL Server",
    "ODBC Driver 17 for SQL Server",
    "ODBC Driver 13 for SQL Server",
    "SQL Server",
)


def _resolve_odbc_driver():
    available = set(pyodbc.drivers())
    for drv in _DRIVER_OPTIONS:
        if drv in available:
            return drv
    raise Exception(f"No SQL Server ODBC driver found. Available drivers: {sorted(available)}")


class DatabaseService:
    """Database service for managing connections and queries"""

    def __init__(self):
        self.config = Config()
        self._odbc_driver = None

    def _get_odbc_driver(self):
        if self._odbc_driver is None:
            self._odbc_driver = _resolve_odbc_driver()
            logger.info("Using ODBC driver: %s", self._odbc_driver)
        return self._odbc_driver

    def get_connection(self, database_name=None):
        """Get database connection"""
        try:
            driver = self._get_odbc_driver()

            conn_str = (
                f"DRIVER={{{driver}}};"
                f"SERVER={self.config.DB_SERVER};"
                f"DATABASE={database_name or self.config.DB_DATABASE};"
                f"UID={self.config.DB_USERNAME};"
                f"PWD={self.config.DB_PASSWORD};"
                "Trusted_Connection=no;"
            )

            if "ODBC Driver 18" in driver:
                conn_str += "Encrypt=yes;TrustServerCertificate=yes;"

            conn = pyodbc.connect(conn_str, timeout=30)
            conn.autocommit = True
            return conn
        except Exception as e:
            logger.error(f"Database connection error: {str(e)}")
            raise

    def execute_query(self, query, params=None, database_name=None):
        """Execute a query and return results"""
        conn = None
        cursor = None
        try:
            conn = self.get_connection(database_name)
            cursor = conn.cursor()

            if params:
                cursor.execute(query, params)
            else:
                cursor.execute(query)

            # Consume result sets for SELECT / EXEC / ODBC CALL (pyodbc needs fetch for procs that return rows)
            query_upper = query.strip().upper()
            uses_fetch = (
                query_upper.startswith("SELECT")
                or query_upper.startswith("WITH")
                or query_upper.startswith("EXEC")
                or query_upper.startswith("{CALL")
            )
            if uses_fetch:
                try:
                    results = cursor.fetchall()
                    if results is not None:
                        return results
                    if cursor.rowcount >= 0:
                        return []
                except pyodbc.ProgrammingError:
                    conn.commit()
                    return cursor.rowcount
            else:
                conn.commit()
                return cursor.rowcount
        except Exception as e:
            logger.error(f"Query execution error: {str(e)}")
            if conn:
                conn.rollback()
            raise
        finally:
            if cursor:
                cursor.close()
            if conn:
                conn.close()

    def execute_sproc_two_result_sets(self, query, params=None, database_name=None):
        """
        Run a stored procedure (or batch) that returns two consecutive SELECT result sets.
        Returns (first_rows, second_rows) as lists of rows from cursor.fetchall().
        """
        conn = None
        cursor = None
        try:
            conn = self.get_connection(database_name)
            cursor = conn.cursor()
            if params:
                cursor.execute(query, params)
            else:
                cursor.execute(query)
            first = cursor.fetchall()
            if not cursor.nextset():
                return first, []
            second = cursor.fetchall()
            return first, second
        except Exception as e:
            logger.error(f"Sproc two-result-set execution error: {str(e)}")
            if conn:
                conn.rollback()
            raise
        finally:
            if cursor:
                cursor.close()
            if conn:
                conn.close()

# Global instance
db_service = DatabaseService()
