import platform
import sys


def main():
    print("Remote Python Test: SUCCESS")
    print(f"Operating System: {platform.system()}")
    print(f"Python Version: {sys.version.split()[0]}")
    print(f"Python Interpreter: {sys.executable}")


if __name__ == "__main__":
    main()
