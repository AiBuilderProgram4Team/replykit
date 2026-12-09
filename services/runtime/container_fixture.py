from pathlib import Path

from services.runtime.dev_gateway import create_dev_app, serve


def main() -> None:
    try:
        with Path("/run/secrets/runtime_bearer").open(encoding="ascii") as secret:
            token = secret.read(130).removesuffix("\n")
        if len(token) > 128:
            raise ValueError("fixture bearer too long")
        app = create_dev_app(token, limited=True)
    except (OSError, ValueError):
        raise SystemExit("mount a random URL-safe fixture bearer as runtime_bearer") from None
    serve(app, host="0.0.0.0", port=8765)


if __name__ == "__main__":
    main()
