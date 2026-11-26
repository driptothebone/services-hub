# Sample service manifest

[`local-web-endpoint.service.json`](local-web-endpoint.service.json) is a schema-version-1 example for a supervised Python static server. Copy it and set `cwd` to a directory you intend to serve. Check that `command` points to your Python 3 executable (for example, a virtual environment’s interpreter). See the [manifest reference](../docs/EXTENSIBILITY.md) for field definitions.

- The `--bind 127.0.0.1` argument limits the server to this Mac. The HTTP health check expects status 200 from `http://127.0.0.1:8000/`; changing its URL does not change the server’s bind address.
- Use **Add from file…** to link the file or `services-hub add PATH` to import a copy. A new manifest is observed only. Review and trust it, then grant control in **Edit** before using its on/off switch.
- Turning it off requests a stop only for a process Services Hub owns. **Remove Only** removes monitoring, not the running process. **Stop & Remove** also requests a stop for a trusted, opted-in item.
- The example contains no credentials. Do not put secret values in `env` or publish a customized manifest containing private paths.
