"""
OneDrive Storage Service using Microsoft Graph API

This service handles all file operations with OneDrive:
- Upload files
- Download files
- Delete files
- List files
- Create folders

All operations use app-only authentication (client credentials flow).
"""

import os
import base64
import logging
import time
from typing import Optional, Dict, List, Tuple, BinaryIO
from msal import ConfidentialClientApplication
import requests
from app.config import Config

logger = logging.getLogger(__name__)

class OneDriveStorageService:
    """Service for interacting with OneDrive via Microsoft Graph API"""
    
    def __init__(self):
        self.config = Config()
        self.tenant_id = self.config.AZURE_AD_TENANT_ID
        self.client_id = self.config.AZURE_AD_CLIENT_ID
        self.client_secret = self.config.AZURE_AD_CLIENT_SECRET
        self.drive_id = self.config.ONEDRIVE_DEFAULT_DRIVE_ID
        self.base_path = self.config.ONEDRIVE_BASE_PATH
        
        if not all([self.tenant_id, self.client_id, self.client_secret, self.drive_id]):
            logger.warning("OneDrive configuration incomplete. File operations will fail.")
        
        self.authority = f"https://login.microsoftonline.com/{self.tenant_id}"
        self.scope = ["https://graph.microsoft.com/.default"]
        self.graph_api_base = "https://graph.microsoft.com/v1.0"
        self._token_cache = None
        self._token_expires_at = 0
    
    def _get_access_token(self) -> str:
        """Get access token using client credentials flow (app-only)"""
        # Check if we have a valid cached token
        if self._token_cache and time.time() < self._token_expires_at:
            return self._token_cache
        
        app = ConfidentialClientApplication(
            client_id=self.client_id,
            client_credential=self.client_secret,
            authority=self.authority
        )
        
        result = app.acquire_token_for_client(scopes=self.scope)
        
        if "access_token" in result:
            self._token_cache = result["access_token"]
            # Set expiration to 5 minutes before actual expiry for safety
            expires_in = result.get("expires_in", 3600) - 300
            self._token_expires_at = time.time() + expires_in
            return self._token_cache
        else:
            error = result.get('error_description', 'Unknown error')
            logger.error(f"Failed to acquire token: {error}")
            raise Exception(f"Authentication failed: {error}")
    
    def _make_request(self, method: str, url: str, **kwargs) -> requests.Response:
        """Make HTTP request with retry logic and error handling"""
        token = self._get_access_token()
        headers = kwargs.pop('headers', {})
        headers['Authorization'] = f"Bearer {token}"
        headers.setdefault('Content-Type', 'application/json')
        
        max_retries = 3
        retry_delay = 1
        
        for attempt in range(max_retries):
            try:
                response = requests.request(method, url, headers=headers, **kwargs)
                
                # Handle throttling (HTTP 429)
                if response.status_code == 429:
                    retry_after = int(response.headers.get('Retry-After', retry_delay))
                    if attempt < max_retries - 1:
                        logger.warning(f"Rate limited. Retrying after {retry_after} seconds...")
                        time.sleep(retry_after)
                        continue
                
                # Handle server errors (5xx) with exponential backoff
                if 500 <= response.status_code < 600:
                    if attempt < max_retries - 1:
                        wait_time = retry_delay * (2 ** attempt)
                        logger.warning(f"Server error {response.status_code}. Retrying after {wait_time} seconds...")
                        time.sleep(wait_time)
                        continue
                
                return response
                
            except requests.exceptions.RequestException as e:
                if attempt < max_retries - 1:
                    wait_time = retry_delay * (2 ** attempt)
                    logger.warning(f"Request failed: {e}. Retrying after {wait_time} seconds...")
                    time.sleep(wait_time)
                else:
                    raise
        
        return response
    
    def _ensure_folder_exists(self, folder_path: str) -> Optional[str]:
        """
        Ensure folder exists, creating it if necessary.
        Returns the itemId of the folder.
        """
        if not folder_path or folder_path == '/':
            # Return root folder
            url = f"{self.graph_api_base}/drives/{self.drive_id}/root"
            response = self._make_request('GET', url)
            if response.status_code == 200:
                return response.json().get('id')
            return None
        
        # Normalize path (remove leading/trailing slashes)
        path_parts = [p for p in folder_path.strip('/').split('/') if p]
        current_path = ''
        current_item_id = None
        
        for part in path_parts:
            current_path = f"{current_path}/{part}" if current_path else part
            
            # Check if folder exists
            url = f"{self.graph_api_base}/drives/{self.drive_id}/root:/{current_path}:"
            response = self._make_request('GET', url)
            
            if response.status_code == 200:
                # Folder exists
                current_item_id = response.json().get('id')
            elif response.status_code == 404:
                # Folder doesn't exist, create it
                parent_id = current_item_id if current_item_id else 'root'
                create_url = f"{self.graph_api_base}/drives/{self.drive_id}/items/{parent_id}/children"
                create_data = {
                    "name": part,
                    "folder": {},
                    "@microsoft.graph.conflictBehavior": "rename"
                }
                create_response = self._make_request('POST', create_url, json=create_data)
                
                if create_response.status_code in [200, 201]:
                    current_item_id = create_response.json().get('id')
                    logger.info(f"Created folder: {current_path}")
                else:
                    logger.error(f"Failed to create folder {current_path}: {create_response.text}")
                    raise Exception(f"Failed to create folder: {create_response.text}")
            else:
                logger.error(f"Error checking folder {current_path}: {response.text}")
                raise Exception(f"Error accessing folder: {response.text}")
        
        return current_item_id
    
    def upload_file(
        self,
        file_content: bytes,
        file_name: str,
        folder_path: str,
        content_type: Optional[str] = None
    ) -> Dict:
        """
        Upload a file to OneDrive.
        
        Args:
            file_content: File content as bytes
            file_name: Name of the file
            folder_path: Path within base_path (e.g., "Customer ABC/Record 1")
            content_type: MIME type of the file
            
        Returns:
            Dict with driveId, itemId, webUrl, path, fileName, size, contentType
        """
        # Ensure base folder exists
        base_folder_id = self._ensure_folder_exists(self.base_path)
        if not base_folder_id:
            raise Exception(f"Failed to access base folder: {self.base_path}")
        
        # Ensure target folder exists
        full_folder_path = f"{self.base_path}/{folder_path}" if folder_path else self.base_path
        folder_id = self._ensure_folder_exists(full_folder_path)
        if not folder_id:
            raise Exception(f"Failed to create folder: {full_folder_path}")
        
        # Sanitize filename
        safe_filename = file_name.replace('/', '_').replace('\\', '_')
        
        # Upload file
        upload_url = f"{self.graph_api_base}/drives/{self.drive_id}/items/{folder_id}:/{safe_filename}:/content"
        
        headers = {}
        if content_type:
            headers['Content-Type'] = content_type
        
        response = self._make_request('PUT', upload_url, data=file_content, headers=headers)
        
        if response.status_code in [200, 201]:
            item_data = response.json()
            file_size = len(file_content)
            
            return {
                'driveId': item_data.get('parentReference', {}).get('driveId'),
                'itemId': item_data.get('id'),
                'webUrl': item_data.get('webUrl'),
                'path': full_folder_path,
                'fileName': safe_filename,
                'size': file_size,
                'contentType': content_type or item_data.get('file', {}).get('mimeType', 'application/octet-stream'),
                'createdBy': item_data.get('createdBy', {}).get('user', {}).get('displayName', ''),
                'createdAt': item_data.get('createdDateTime', '')
            }
        else:
            error_msg = f"Upload failed: {response.text}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def download_file(self, item_id: str) -> Tuple[bytes, str]:
        """
        Download a file from OneDrive by itemId.
        
        Returns:
            Tuple of (file_content_bytes, content_type)
        """
        url = f"{self.graph_api_base}/drives/{self.drive_id}/items/{item_id}/content"
        response = self._make_request('GET', url)
        
        if response.status_code == 200:
            content_type = response.headers.get('Content-Type', 'application/octet-stream')
            return response.content, content_type
        else:
            error_msg = f"Download failed: {response.text}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def delete_file(self, item_id: str) -> bool:
        """Delete a file from OneDrive by itemId"""
        url = f"{self.graph_api_base}/drives/{self.drive_id}/items/{item_id}"
        response = self._make_request('DELETE', url)
        
        if response.status_code == 204:
            return True
        else:
            error_msg = f"Delete failed: {response.text}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def get_file_metadata(self, item_id: str) -> Dict:
        """Get file metadata by itemId"""
        url = f"{self.graph_api_base}/drives/{self.drive_id}/items/{item_id}"
        response = self._make_request('GET', url)
        
        if response.status_code == 200:
            item_data = response.json()
            return {
                'driveId': item_data.get('parentReference', {}).get('driveId'),
                'itemId': item_data.get('id'),
                'webUrl': item_data.get('webUrl'),
                'path': item_data.get('parentReference', {}).get('path', ''),
                'fileName': item_data.get('name'),
                'size': item_data.get('size', 0),
                'contentType': item_data.get('file', {}).get('mimeType', 'application/octet-stream'),
                'createdBy': item_data.get('createdBy', {}).get('user', {}).get('displayName', ''),
                'createdAt': item_data.get('createdDateTime', ''),
                'modifiedAt': item_data.get('lastModifiedDateTime', '')
            }
        else:
            error_msg = f"Failed to get metadata: {response.text}"
            logger.error(error_msg)
            raise Exception(error_msg)

    def _encode_share_id(self, web_url: str) -> str:
        """Encode a sharing URL into a Graph shareId."""
        encoded = base64.urlsafe_b64encode(web_url.encode('utf-8')).decode('utf-8').rstrip('=')
        return f"u!{encoded}"

    def get_item_by_web_url(self, web_url: str) -> Optional[Dict]:
        """
        Get drive item metadata using a webUrl (share link).
        Returns item metadata dict or None if not found.
        """
        share_id = self._encode_share_id(web_url)
        url = f"{self.graph_api_base}/shares/{share_id}/driveItem"
        response = self._make_request('GET', url)

        if response.status_code == 200:
            item_data = response.json()
            return {
                'driveId': item_data.get('parentReference', {}).get('driveId'),
                'itemId': item_data.get('id'),
                'webUrl': item_data.get('webUrl'),
                'path': item_data.get('parentReference', {}).get('path', ''),
                'fileName': item_data.get('name'),
                'size': item_data.get('size', 0),
                'contentType': item_data.get('file', {}).get('mimeType', 'application/octet-stream'),
                'createdBy': item_data.get('createdBy', {}).get('user', {}).get('displayName', ''),
                'createdAt': item_data.get('createdDateTime', ''),
                'modifiedAt': item_data.get('lastModifiedDateTime', '')
            }
        if response.status_code == 404:
            return None
        if response.status_code == 403:
            try:
                error_code = response.json().get('error', {}).get('innerError', {}).get('code') or \
                    response.json().get('error', {}).get('code')
            except Exception:
                error_code = None
            if error_code in ['sharesAccessDenied', 'accessDenied', 'itemNotFound']:
                return None

        error_msg = f"Failed to get metadata by webUrl: {response.text}"
        logger.error(error_msg)
        raise Exception(error_msg)

    def delete_by_web_url(self, web_url: str) -> bool:
        """Delete a file from OneDrive by its webUrl (share link)."""
        item = self.get_item_by_web_url(web_url)
        if not item or not item.get('itemId'):
            return False
        return self.delete_file(item['itemId'])

# Azure Blob Storage Service
try:
    from azure.storage.blob import BlobServiceClient, BlobClient, ContainerClient
    from azure.identity import DefaultAzureCredential, ClientSecretCredential
    from azure.core.exceptions import AzureError
    AZURE_BLOB_AVAILABLE = True
except ImportError:
    AZURE_BLOB_AVAILABLE = False
    logger.warning("Azure Blob Storage libraries not installed. Install with: pip install azure-storage-blob azure-identity")

class AzureBlobStorageService:
    """Service for interacting with Azure Blob Storage"""
    
    def __init__(self):
        self.config = Config()
        # Use getattr with fallback to environment variables for robustness
        self.account_name = getattr(self.config, 'AZURE_STORAGE_ACCOUNT_NAME', '') or os.environ.get('AZURE_STORAGE_ACCOUNT_NAME', '')
        self.container_name = getattr(self.config, 'AZURE_STORAGE_CONTAINER_NAME', 'corporate-guarantees') or os.environ.get('AZURE_STORAGE_CONTAINER_NAME', 'corporate-guarantees')
        self.connection_string = getattr(self.config, 'AZURE_STORAGE_CONNECTION_STRING', '') or os.environ.get('AZURE_STORAGE_CONNECTION_STRING', '')
        self.account_url = getattr(self.config, 'AZURE_STORAGE_ACCOUNT_URL', '') or os.environ.get('AZURE_STORAGE_ACCOUNT_URL', '')
        
        if not AZURE_BLOB_AVAILABLE:
            raise ImportError("Azure Blob Storage libraries not installed")
        
        # Initialize blob service client with optimized connection settings
        if self.connection_string:
            # Use connection string authentication with optimized settings
            self.blob_service_client = BlobServiceClient.from_connection_string(
                self.connection_string,
                connection_timeout=60,
                read_timeout=300
            )
        elif self.account_url:
            # Use Azure AD authentication with optimized settings
            tenant_id = getattr(self.config, 'AZURE_AD_TENANT_ID', '') or os.environ.get('AZURE_AD_TENANT_ID', '')
            client_id = getattr(self.config, 'AZURE_AD_CLIENT_ID', '') or os.environ.get('AZURE_AD_CLIENT_ID', '')
            client_secret = getattr(self.config, 'AZURE_AD_CLIENT_SECRET', '') or os.environ.get('AZURE_AD_CLIENT_SECRET', '')
            
            if not tenant_id:
                raise ValueError("AZURE_AD_TENANT_ID is required when using Azure AD authentication")
            
            credential = ClientSecretCredential(
                tenant_id=tenant_id,
                client_id=client_id,
                client_secret=client_secret
            )
            self.blob_service_client = BlobServiceClient(
                account_url=self.account_url,
                credential=credential,
                connection_timeout=60,
                read_timeout=300
            )
        else:
            logger.warning("Azure Blob Storage configuration incomplete. Need either connection string or account URL with Azure AD credentials.")
            self.blob_service_client = None
        
        # Ensure container exists
        if self.blob_service_client:
            try:
                container_client = self.blob_service_client.get_container_client(self.container_name)
                if not container_client.exists():
                    container_client.create_container()
                    logger.info(f"Created container: {self.container_name}")
            except Exception as e:
                logger.error(f"Error ensuring container exists: {e}")
    
    def _get_blob_path(self, folder_path: str, file_name: str) -> str:
        """Build blob path from folder path and file name"""
        # Normalize path: remove leading/trailing slashes, replace backslashes
        folder = folder_path.strip('/\\').replace('\\', '/')
        file_name = file_name.replace('\\', '/')
        
        if folder:
            return f"{folder}/{file_name}"
        return file_name
    
    def upload_file(
        self,
        file_content: bytes,
        file_name: str,
        folder_path: str,
        content_type: Optional[str] = None,
        file_stream=None  # Optional: file-like object for streaming
    ) -> Dict:
        """
        Upload a file to Azure Blob Storage with optimized performance.
        
        Args:
            file_content: File content as bytes (used if file_stream is None)
            file_name: Name of the file
            folder_path: Path within container (e.g., "Corporate Guarantees/Customer ABC")
            content_type: MIME type of the file
            file_stream: Optional file-like object for streaming upload (faster)
            
        Returns:
            Dict with blob_name, url, size, contentType, etc.
        """
        if not self.blob_service_client:
            raise Exception("Azure Blob Storage not configured")
        
        # Build blob path
        blob_name = self._get_blob_path(folder_path, file_name)
        
        # Get blob client
        blob_client = self.blob_service_client.get_blob_client(
            container=self.container_name,
            blob=blob_name
        )
        
        # Upload file with optimized settings for better performance
        try:
            # Determine file size
            if file_stream:
                # Get file size from stream if possible
                try:
                    file_stream.seek(0, 2)  # Seek to end
                    file_size = file_stream.tell()
                    file_stream.seek(0)  # Reset to beginning
                except:
                    file_size = len(file_content) if file_content else 0
            else:
                file_size = len(file_content)
            
            # Use streaming upload for better performance
            upload_data = file_stream if file_stream else file_content
            
            # For files larger than 2MB, use chunked upload with higher concurrency
            if file_size > 2 * 1024 * 1024:  # 2MB threshold (lowered for better performance)
                # Use chunked upload with higher concurrency for large files
                blob_client.upload_blob(
                    data=upload_data,
                    content_type=content_type or 'application/octet-stream',
                    overwrite=True,
                    max_concurrency=8,  # Increased to 8 parallel chunks
                    connection_timeout=300,  # 5 minute timeout
                    read_timeout=300
                )
            else:
                # For smaller files, use standard upload with optimized settings
                blob_client.upload_blob(
                    data=upload_data,
                    content_type=content_type or 'application/octet-stream',
                    overwrite=True,
                    connection_timeout=30,  # Reduced timeout for small files
                    read_timeout=30
                )
            
            # Generate URL
            blob_url = blob_client.url
            
            return {
                'blob_name': blob_name,
                'itemId': blob_name,  # For compatibility with OneDrive interface
                'webUrl': blob_url,
                'url': blob_url,
                'fileName': file_name,
                'size': file_size,
                'contentType': content_type or 'application/octet-stream',
                'path': folder_path,
                'driveId': self.container_name,  # For compatibility
                'createdAt': None  # Blob storage doesn't return creation time in upload
            }
        except AzureError as e:
            error_msg = f"Upload failed: {str(e)}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def download_file(self, blob_name: str) -> Tuple[bytes, str]:
        """
        Download a file from Azure Blob Storage by blob name.
        
        Returns:
            Tuple of (file_content_bytes, content_type)
        """
        if not self.blob_service_client:
            raise Exception("Azure Blob Storage not configured")
        
        blob_client = self.blob_service_client.get_blob_client(
            container=self.container_name,
            blob=blob_name
        )
        
        try:
            # Get blob properties first to get content type
            properties = blob_client.get_blob_properties()
            content_type = 'application/octet-stream'
            
            # Try different ways to access content_type (depends on Azure SDK version)
            if hasattr(properties, 'content_settings') and properties.content_settings:
                if hasattr(properties.content_settings, 'content_type') and properties.content_settings.content_type:
                    content_type = properties.content_settings.content_type
            elif hasattr(properties, 'content_type') and properties.content_type:
                content_type = properties.content_type
            
            # Download blob
            blob_data = blob_client.download_blob()
            content = blob_data.readall()
            
            return content, content_type
        except AzureError as e:
            error_msg = f"Download failed: {str(e)}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def delete_file(self, blob_name: str) -> bool:
        """Delete a file from Azure Blob Storage by blob name"""
        if not self.blob_service_client:
            raise Exception("Azure Blob Storage not configured")
        
        blob_client = self.blob_service_client.get_blob_client(
            container=self.container_name,
            blob=blob_name
        )
        
        try:
            blob_client.delete_blob()
            return True
        except AzureError as e:
            error_msg = f"Delete failed: {str(e)}"
            logger.error(error_msg)
            raise Exception(error_msg)
    
    def get_file_metadata(self, blob_name: str) -> Dict:
        """Get file metadata by blob name"""
        if not self.blob_service_client:
            raise Exception("Azure Blob Storage not configured")
        
        blob_client = self.blob_service_client.get_blob_client(
            container=self.container_name,
            blob=blob_name
        )
        
        try:
            properties = blob_client.get_blob_properties()
            
            return {
                'blob_name': blob_name,
                'itemId': blob_name,
                'webUrl': blob_client.url,
                'url': blob_client.url,
                'fileName': blob_name.split('/')[-1],
                'size': properties.size,
                'contentType': properties.content_type or 'application/octet-stream',
                'createdAt': properties.creation_time.isoformat() if properties.creation_time else None,
                'modifiedAt': properties.last_modified.isoformat() if properties.last_modified else None,
                'driveId': self.container_name
            }
        except AzureError as e:
            error_msg = f"Failed to get metadata: {str(e)}"
            logger.error(error_msg)
            raise Exception(error_msg)

# Storage service factory - Azure Blob Storage only
def get_storage_service():
    """Get Azure Blob Storage service - OneDrive fallback removed"""
    config = Config()
    
    # Check if Azure Blob Storage libraries are installed
    if not AZURE_BLOB_AVAILABLE:
        raise ImportError(
            "Azure Blob Storage libraries not installed. "
            "Please install with: pip install azure-storage-blob azure-identity"
        )
    
    # Get configuration values with defensive access
    connection_string = getattr(config, 'AZURE_STORAGE_CONNECTION_STRING', '') or os.environ.get('AZURE_STORAGE_CONNECTION_STRING', '')
    account_url = getattr(config, 'AZURE_STORAGE_ACCOUNT_URL', '') or os.environ.get('AZURE_STORAGE_ACCOUNT_URL', '')
    tenant_id = getattr(config, 'AZURE_AD_TENANT_ID', '') or os.environ.get('AZURE_AD_TENANT_ID', '')
    
    # Check if Azure Blob Storage is configured
    if not (connection_string or (account_url and tenant_id)):
        raise ValueError(
            "Azure Blob Storage is not configured. "
            "Please set either AZURE_STORAGE_CONNECTION_STRING or "
            "AZURE_STORAGE_ACCOUNT_URL with Azure AD credentials in your environment variables."
        )
    
    # Initialize Azure Blob Storage
    try:
        return AzureBlobStorageService()
    except Exception as e:
        logger.error(f"Failed to initialize Azure Blob Storage: {e}")
        raise Exception(
            f"Failed to initialize Azure Blob Storage: {e}. "
            "Please check your Azure Storage configuration."
        )

# Global instance - lazy initialization to avoid errors at import time
_storage_service_instance = None

def get_storage_service_instance():
    """Get or create the storage service instance (lazy initialization)"""
    global _storage_service_instance
    if _storage_service_instance is None:
        _storage_service_instance = get_storage_service()
    return _storage_service_instance

# For backward compatibility, create a property-like accessor
class StorageServiceProxy:
    """Proxy class that lazily initializes storage service"""
    def __getattr__(self, name):
        service = get_storage_service_instance()
        return getattr(service, name)

storage_service = StorageServiceProxy()

