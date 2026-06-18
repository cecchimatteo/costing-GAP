#!/usr/bin/env python3
"""
Simple Windows server launcher for Costing Gap.
Run with: python run_windows.py
"""

import sys
from pathlib import Path

# Add the current directory to Python path
current_dir = Path(__file__).parent
sys.path.insert(0, str(current_dir))

try:
    from app import create_app

    print("=" * 60)
    print("Costing Gap")
    print("=" * 60)
    print("Server: http://localhost:5001")
    print("Development mode")
    print("=" * 60)
    print("Starting server... Press Ctrl+C to stop")
    print("=" * 60)

    app = create_app()
    app.run(host='0.0.0.0', port=5001, debug=True, use_reloader=False)

except ImportError as e:
    print(f"Error: {e}")
    print("Make sure you're in the correct directory and all dependencies are installed")
    print("Run: pip install -r requirements.txt")
    input("Press Enter to exit...")

except Exception as e:
    print(f"Server error: {e}")
    input("Press Enter to exit...")
