import os

# --------------------------------------------------------------------------
# HELPERS
# --------------------------------------------------------------------------

script = 'config'

# for debugging
def log(msg: str) -> None:
    print(f"[{os.path.basename(script)}] {msg}", flush=True)

def getenv(key, default):
    # os.getenv with log messages
    if key in os.environ:
        return os.environ[key]
    else:
        log(f"environment variable {key} did not exist, using default value ({default})")
    return default

def getenvtype(key, default, converter, name):
    # similar to getenv, but returns a value from the converter
    # returns default if the environment value is not valid
    if key in os.environ:
        try:
            return converter(os.environ[key])
        except ValueError:
            log(f"environment variable {key} was not a valid {name} ({os.environ[key]}), using default value ({default})")
    else:
        log(f"environment variable {key} did not exist, using default value ({default})")
    return default

def getenvint(key, default):
    return getenvtype(key, default, int, 'integer')

# --------------------------------------------------------------------------
# COMMON CONFIGURATION
# --------------------------------------------------------------------------

DB_HOST = getenv("DB_HOST", "db")
DB_PORT = getenvint("DB_PORT", 5432)
DB_NAME = getenv("POSTGRES_DB", "ragdb")
DB_USER = getenv("POSTGRES_USER", "raguser")
DB_PASSWORD = os.environ["POSTGRES_PASSWORD"] 

OLLAMA_URL = getenv("OLLAMA_URL", "http://inference-lb:11434")
CHAT_MODEL = getenv("CHAT_MODEL", "llama3.2:3b")
EMBED_MODEL = getenv("EMBED_MODEL", "nomic-embed-text")