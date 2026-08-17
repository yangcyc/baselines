"""Raise the docker SDK's default API timeout for the SWE-bench Pro evaluator.

swe_bench_pro_eval.py's local-docker path calls `docker.from_env()` without a
timeout, so the SDK default of 60s applies to *every* API call it makes --
including `container.wait()`. Any instance whose test suite takes longer than a
minute therefore raises ReadTimeout, produces no output.json, and is recorded as
unresolved without its tests ever having finished. On this sweep that was the
last 7 instances, all of them slow suites (internetarchive/openlibrary,
gravitational/teleport).

The timeout is not configurable by argument or environment: `from_env()` reads
`DEFAULT_TIMEOUT_SECONDS`, and the modules that use it bind the value at import
time. sitecustomize runs before any user code, so re-binding it in each of those
namespaces here changes the default without modifying the harness.
"""

import docker.api.client
import docker.client
import docker.constants

_TIMEOUT = 3600

for _module in (docker.constants, docker.client, docker.api.client):
    _module.DEFAULT_TIMEOUT_SECONDS = _TIMEOUT
