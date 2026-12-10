import argparse
import json
import os
from pathlib import Path

from clients.communication.client import CommunicationClient

FIXTURE = Path(__file__).resolve().parents[2] / "tests/fixtures/contracts/execute.json"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("origin", help="literal IPv4 loopback origin and port")
    args = parser.parse_args()
    token = os.environ.get("REPLYKIT_COMMUNICATION_TOKEN")
    if not token:
        parser.error("REPLYKIT_COMMUNICATION_TOKEN is required")

    client = CommunicationClient(args.origin, token)
    operations = client.discover()
    if "generate_reply" not in operations:
        raise SystemExit("the fixture does not grant generate_reply")
    request = json.loads(FIXTURE.read_text(encoding="utf-8"))["request"]
    result = client.invoke("generate_reply", request)
    print(json.dumps({"ops": list(operations), "status": result["status"],
                      "candidate_count": len(result["candidates"])}))


if __name__ == "__main__":
    main()
