import sys

print("================================")
print("低轨卫星多星协同计算任务调度系统")
print("================================")
print(f"Python version: {sys.version.split()[0]}")
print(f"Python executable: {sys.executable}")

if sys.prefix != sys.base_prefix:
    print("Virtual environment: ENABLED")
else:
    print("Virtual environment: DISABLED")
    raise SystemExit("Python virtual environment is not active.")

print("Environment test: SUCCESS")
