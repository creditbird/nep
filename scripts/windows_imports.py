"""On Windows: check every listed system-DLL import with GetProcAddress.

Fails when the "unresolved" marks in scripts/imports/x86_64-windows.txt disagree with
what this host exports. SQLite and OpenSSL are not system DLLs and are skipped.
"""

import ctypes
import pathlib
import sys

SKIPPED = ("sqlite3.dll", "libcrypto-3-x64.dll", "libssl-3-x64.dll")

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
get_proc = kernel32.GetProcAddress
get_proc.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
get_proc.restype = ctypes.c_void_p

wrong, unresolved, checked = [], [], 0
listing = pathlib.Path(__file__).parent / "imports" / "x86_64-windows.txt"
for line in listing.read_text().splitlines():
    lib, sym, *mark = line.split()
    if lib in SKIPPED:
        continue
    found = bool(get_proc(ctypes.WinDLL(lib)._handle, sym.encode()))
    checked += 1
    if not found:
        unresolved.append(f"{lib} {sym}")
    if found == (mark == ["unresolved"]):
        wrong.append(f"{lib} {sym}: exported={found}")

print(f"checked {checked} system imports, {len(unresolved)} not exported:")
print("\n".join(unresolved))
if wrong:
    print("list marks disagree with this host:\n" + "\n".join(wrong))
    sys.exit(1)
