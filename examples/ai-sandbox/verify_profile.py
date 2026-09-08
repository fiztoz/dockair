"""Run with: bin/dockair sandbox examples/ai-sandbox/verify_profile.py"""
import platform
import socket

assert platform.system() == "Linux", "Expected a Linux guest"

try:
    with open("/workspace/should-not-be-created", "w") as output:
        output.write("unexpected writable host mount")
except OSError:
    print("read-only script mount: verified")
else:
    raise AssertionError("The script mount is writable")

try:
    connection = socket.create_connection(("1.1.1.1", 443), timeout=1)
except OSError:
    print("outbound connection blocked: verified")
else:
    connection.close()
    raise AssertionError("The isolated guest unexpectedly reached the network")

print("sandbox-profile-ok")
