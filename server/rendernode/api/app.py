"""FastAPI application factory."""

from __future__ import annotations

import asyncio
import logging
from contextlib import asynccontextmanager, suppress

import anyio
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse

from ..config import Settings
from ..db import Database
from ..discovery import MdnsAdvertiser
from ..errors import ApiError, error_body
from ..jobs.service import JobService
from ..storage.uploads import UploadStore
from ..workers.service import PairingService, WorkerService, get_server_id
from . import routes_agent, routes_pair, routes_worker_jobs, routes_workers

logger = logging.getLogger("rendernode")


async def _sweeper(app: FastAPI) -> None:
    interval = max(0.2, float(app.state.settings.sweeper_interval_seconds))
    while True:
        try:
            await anyio.to_thread.run_sync(app.state.jobs.sweep)
        except Exception:  # pragma: no cover - defensive logging only
            logger.exception("sweeper iteration failed")
        await asyncio.sleep(interval)


def create_app(settings: Settings) -> FastAPI:
    settings.ensure_directories()
    db = Database(settings.db_path)
    db.initialize()
    uploads = UploadStore(settings, db)
    workers = WorkerService(settings, db)
    pairing = PairingService(settings, db)
    jobs = JobService(settings, db, uploads)
    server_id = get_server_id(db)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        task = asyncio.create_task(_sweeper(app))
        advertiser = MdnsAdvertiser(settings, server_id)
        advertiser.start()
        app.state.mdns = advertiser
        try:
            yield
        finally:
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task
            advertiser.stop()

    app = FastAPI(
        title="RenderNode",
        description="PC-side master server for iPhone video-encoding workers.",
        version=settings.version,
        lifespan=lifespan,
        docs_url="/api/docs",
        redoc_url=None,
        openapi_url="/api/openapi.json",
    )
    app.state.settings = settings
    app.state.db = db
    app.state.uploads = uploads
    app.state.workers = workers
    app.state.pairing = pairing
    app.state.jobs = jobs
    app.state.mdns = None

    @app.exception_handler(ApiError)
    async def _api_error(request: Request, exc: ApiError) -> JSONResponse:
        return JSONResponse(
            status_code=exc.status_code,
            content=error_body(exc.code, exc.message, exc.details),
            headers=exc.headers,
        )

    @app.exception_handler(RequestValidationError)
    async def _validation_error(request: Request, exc: RequestValidationError) -> JSONResponse:
        details = [
            {
                "loc": [str(part) for part in error.get("loc", [])],
                "msg": str(error.get("msg", "invalid value")),
                "type": str(error.get("type", "value_error")),
            }
            for error in exc.errors()[:20]
        ]
        return JSONResponse(
            status_code=422,
            content=error_body("VALIDATION_ERROR", "request validation failed", details),
        )

    app.include_router(routes_pair.router, prefix="/api", tags=["server"])
    app.include_router(routes_workers.router, prefix="/api", tags=["workers"])
    app.include_router(routes_worker_jobs.router, prefix="/api", tags=["worker-jobs"])
    app.include_router(routes_agent.router, prefix="/api", tags=["agent"])

    @app.get("/openapi.json", include_in_schema=False)
    def openapi_alias() -> dict:
        """Alias for /api/openapi.json so generic OpenAPI clients find it."""

        return app.openapi()

    @app.get("/healthz", include_in_schema=False)
    def healthz() -> dict:
        from ..serializers import iso
        from ..workers.service import get_server_id
        from ..db import now

        return {
            "status": "ok",
            "version": settings.version,
            "protocol_version": settings.protocol_version,
            "server_name": settings.server_name,
            "server_id": get_server_id(db),
            "time": iso(now()),
        }

    return app


def run(settings: Settings, *, host: str | None = None, port: int | None = None, log_level: str = "info") -> None:
    import uvicorn

    uvicorn.run(
        create_app(settings),
        host=host or settings.host,
        port=port or settings.port,
        log_level=log_level,
    )
