"""Application configuration using Pydantic Settings."""

from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Application settings loaded from environment variables."""

    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",
    )

    # Database (hosted providers commonly give postgresql://, we convert to asyncpg)
    database_url: str = "postgresql+asyncpg://user:password@localhost:5432/thuk"

    # LLM providers (operator-level keys)
    anthropic_api_key: str = ""  # Claude Haiku, used first when set
    groq_api_key: str = ""
    gemini_api_key: str = ""
    openai_api_key: str = ""  # Emergency fallback only

    # Database SSL — set True for Supabase / any hosted PostgreSQL, False for local
    db_ssl: bool = False

    # Auth
    jwt_secret: str = "change-me-in-production"

    # Encryption (kept for any future field-level encryption needs)
    encryption_key: str = ""

    # Redis URL
    redis_url: str = "redis://localhost:6379"

    # Server
    host: str = "0.0.0.0"
    port: int = 8000
    debug: bool = False

    # Webhook
    webhook_base_url: str = ""

    @property
    def async_database_url(self) -> str:
        """Get async database URL for SQLAlchemy async engine.

        Hosted providers give postgresql://, but we need postgresql+asyncpg://
        """
        url = self.database_url
        if url.startswith("postgresql://"):
            url = url.replace("postgresql://", "postgresql+asyncpg://", 1)
        elif url.startswith("postgres://"):
            url = url.replace("postgres://", "postgresql+asyncpg://", 1)

        # asyncpg does not support sslmode in the URL query string
        import urllib.parse
        parsed = urllib.parse.urlparse(url)
        query = dict(urllib.parse.parse_qsl(parsed.query))
        query.pop("sslmode", None)
        new_query = urllib.parse.urlencode(query)

        return urllib.parse.urlunparse(
            (parsed.scheme, parsed.netloc, parsed.path, parsed.params, new_query, parsed.fragment)
        )

    @property
    def sync_database_url(self) -> str:
        """Get synchronous database URL for Alembic migrations."""
        url = self.database_url
        # Handle various PostgreSQL URL formats
        if url.startswith("postgresql+asyncpg://"):
            url = url.replace("postgresql+asyncpg://", "postgresql+psycopg2://", 1)
        elif url.startswith("postgresql://"):
            url = url.replace("postgresql://", "postgresql+psycopg2://", 1)
        elif url.startswith("postgres://"):
            url = url.replace("postgres://", "postgresql+psycopg2://", 1)
        return url


@lru_cache
def get_settings() -> Settings:
    """Get cached settings instance."""
    return Settings()
