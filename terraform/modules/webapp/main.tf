# ==============================================================================
# MÓDULO WEBAPP — terraform/modules/webapp/main.tf
# ==============================================================================
# Construye la imagen de la aplicación Flask, despliega N réplicas idénticas
# sin estado (stateless) y genera dinámicamente un balanceador Nginx Round-Robin.

# 1. Construcción automática de la imagen Docker de la App Flask
resource "docker_image" "app" {
  name = "pokedex-app:${var.environment}"

  build {
    context = abspath("${path.module}/../../../app")
  }

  # Calcula un hash SHA1 concatenando el contenido de TODOS los archivos de app/.
  # Si modificas app.py, templates o CSS, este valor cambia y obliga a Terraform
  # a reconstruir la imagen automáticamente en el siguiente 'apply'.
  triggers = {
    dir_sha1 = sha1(join("", [
      for f in fileset("${path.module}/../../../app", "**") :
      filesha1("${path.module}/../../../app/${f}")
    ]))
  }
}

# 2. Despliegue de las N réplicas de la aplicación Flask (2 en DEV, 3 en PRO)
resource "docker_container" "app_replicas" {
  count        = var.app_replicas
  name         = "${var.environment}-app-${count.index + 1}"     # Empieza en 1 (dev-app-1, pro-app-1...)
  hostname     = "${var.environment}-app-${count.index + 1}" # Flask lee esto para mostrarlo en la web
  image        = docker_image.app.image_id
  restart      = "unless-stopped" # Alta disponibilidad: si el proceso cae, Docker lo reinicia solo
  network_mode = "bridge"

  # Une las variables obligatorias (PostgreSQL + S3) con las opcionales de Redis.
  # En DEV (redis_host == null) concatena una lista vacía; en PRO inyecta Redis.
  env = concat(
    [
      "DB_HOST=${var.db_host}",
      "DB_NAME=${var.db_name}",
      "DB_USER=${var.db_user}",
      "DB_PASSWORD=${var.db_password}",
      "DB_PORT=5432",
      "MINIO_ENDPOINT=${var.minio_endpoint}",
      "MINIO_ACCESS_KEY=${var.minio_access_key}",
      "MINIO_SECRET_KEY=${var.minio_secret_key}",
      "MINIO_BUCKET=${var.minio_bucket}",
      "MINIO_PUBLIC_URL=${var.minio_public_url}"
    ],
    var.redis_host != null ? [
      "REDIS_HOST=${var.redis_host}",
      "REDIS_PORT=6379"
    ] : []
  )

  # Conecta cada réplica únicamente a la red privada de su entorno (sin puertos al host)
  networks_advanced {
    name = var.network_name
  }

  # Sonda de salud nativa: llama cada 10s al endpoint /health de Flask.
  # Usamos Python en lugar de curl porque python:3.11-slim no trae curl instalado;
  # si /health devuelve HTTP 503 (BD, Redis o S3 caídos), urllib lanza excepción y
  # Docker marca el contenedor como 'unhealthy'.
  healthcheck {
    test     = ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=2)"]
    interval = "10s"
    timeout  = "3s"
    retries  = 3
  }
}

# 3. Imagen oficial de Nginx para el balanceador de carga
resource "docker_image" "nginx" {
  name         = "nginx:latest"
  keep_locally = true # Evita borrar la imagen local al ejecutar 'terraform destroy'
}

# 4. Generación dinámica del archivo de configuración de Nginx
# Toma la plantilla lb.conf.tftpl y le pasa la lista real de nombres creados arriba
# (por ejemplo: ["pro-app-1", "pro-app-2", "pro-app-3"]).
resource "local_file" "nginx_conf" {
  content = templatefile("${path.module}/../../../config/nginx/lb.conf.tftpl", {
    backend_names = docker_container.app_replicas[*].name
  })
  filename = "${path.module}/../../.terraform/nginx_${var.environment}.conf"
}

# 5. Contenedor Balanceador de Carga Nginx (único punto de entrada HTTP de la web)
resource "docker_container" "load_balancer" {
  name         = "${var.environment}-load-balancer"
  image        = docker_image.nginx.image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  # Expone el puerto 80 interno de Nginx en el puerto del entorno (5000 DEV, 5001 PRO)
  ports {
    internal = 80
    external = var.external_port
  }

  networks_advanced {
    name = var.network_name
  }

  # Inyecta la configuración generada por 'local_file' en modo solo lectura
  volumes {
    container_path = "/etc/nginx/nginx.conf"
    host_path      = abspath(local_file.nginx_conf.filename)
    read_only      = true
  }

  # Si cambias app_replicas (ej. de 3 a 4), local_file.nginx_conf cambia de hash y este
  # bloque obliga a Terraform a recrear Nginx para que cargue el nuevo inodo del archivo.
  lifecycle {
    replace_triggered_by = [
      local_file.nginx_conf
    ]
  }
}