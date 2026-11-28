"""Build the private resolver for opt-in Compose project network namespaces."""

from build_manager import build_guest_helper
from verify import PACKAGE


def build_project_dns():
    return build_guest_helper(PACKAGE / "project-dns", "project-dns-cache", "project-dns", "Project networking")


if __name__ == "__main__":
    print(build_project_dns())
