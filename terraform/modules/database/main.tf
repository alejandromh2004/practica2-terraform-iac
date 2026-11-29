# ==============================================================================
# MÓDULO DATABASE — terraform/modules/database/main.tf
# ==============================================================================
# Despliega la capa de datos aislada del entorno:
#   - PostgreSQL 15 con volumen persistente e inicialización automática (DEV y PRO).
#   - Redis 7 como caché en memoria RAM (condicional: solo en PRO).
# Ninguno de los dos contenedores expone puertos al host (0.0.0.0); solo son
# accesibles desde las réplicas Flask dentro de la red privada del entorno.

# 1. Volumen persistente en el host (/var/lib/docker/volumes/)
# Almacena los ficheros físicos de PostgreSQL para que los datos sobrevivan
# aunque el contenedor se detenga, se reinicie o se recree con Terraform.
resource "docker_volume" "db_data" {
  name = "${var.environment}_db_data"
}

# 2. Imagen ligera de PostgreSQL 15 (basada en Alpine Linux)
resource "docker_image" "postgres" {
  name         = "postgres:15-alpine"
  keep_locally = true
}

# 3. Contenedor Base de Datos PostgreSQL
resource "docker_container" "db" {
  name         = "${var.environment}-postgres"
  image        = docker_image.postgres.image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  # Variables oficiales de la imagen Postgres: crean automáticamente la BD,
  # el usuario y su contraseña la primera vez que arranca sobre un volumen vacío.
  env = [
    "POSTGRES_DB=${var.db_name}",
    "POSTGRES_USER=${var.db_user}",
    "POSTGRES_PASSWORD=${var.db_password}"
  ]

  networks_advanced {
    name = var.network_name
  }

  # Volumen nombrado: guarda los datos reales de las tablas de forma persistente
  volumes {
    container_path = "/var/lib/postgresql/data"
    volume_name    = docker_volume.db_data.name
  }

  # Bind mount: inyecta nuestro script SQL en la carpeta especial de arranque.
  # La imagen oficial ejecuta cualquier .sql de esta ruta SOLO si el volumen está vacío.
  volumes {
    container_path = "/docker-entrypoint-initdb.d/init.sql"
    host_path      = abspath("${path.module}/../../../init.sql")
    read_only      = true
  }

  # Sonda de salud nativa: comprueba cada 5s si PostgreSQL acepta conexiones SQL reales
  healthcheck {
    test     = ["CMD-SHELL", "pg_isready -U ${var.db_user} -d ${var.db_name}"]
    interval = "5s"
    timeout  = "5s"
    retries  = 5
  }
}

# 4. Imagen ligera de Redis 7 (solo se descarga/registra si enable_redis = true)
resource "docker_image" "redis" {
  count        = var.enable_redis ? 1 : 0 # Patrón condicional estándar en Terraform
  name         = "redis:7-alpine"
  keep_locally = true
}

# 5. Contenedor Caché Redis (count = 1 en PRO, count = 0 en DEV)
resource "docker_container" "redis" {
  count        = var.enable_redis ? 1 : 0
  name         = "${var.environment}-redis"
  image        = docker_image.redis[0].image_id # Se indexa con [0] porque el recurso usa count
  restart      = "unless-stopped"
  network_mode = "bridge"

  networks_advanced {
    name = var.network_name
  }

  # No lleva volumen persistente a propósito: actúa como caché volátil en RAM
  # (patrón cache-aside). Si se reinicia, Flask vuelve a poblarla desde PostgreSQL.

  # Sonda de salud directa sin shell intermedia: espera respuesta "PONG" de Redis
  healthcheck {
    test     = ["CMD", "redis-cli", "ping"]
    interval = "5s"
    timeout  = "3s"
    retries  = 5
  }
}