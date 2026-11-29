# ==============================================================================
# MÓDULO STORAGE — terraform/modules/storage/main.tf
# ==============================================================================
# Despliega un servidor de almacenamiento de objetos compatible con AWS S3
# (SeaweedFS) para que todas las réplicas web compartan archivos estáticos
# (pokeball.svg y sprites subidos) manteniendo los contenedores Flask stateless.

# 1. Volumen persistente en el host (/var/lib/docker/volumes/)
# Garantiza que las imágenes subidas sobrevivan si el contenedor se destruye o recrea.
resource "docker_volume" "minio_data" {
  name = "${var.environment}_s3_data"
}

# 2. Imagen oficial de SeaweedFS (pasarela S3 ligera + explorador web Filer)
resource "docker_image" "minio" {
  name         = "chrislusf/seaweedfs:latest"
  keep_locally = true # Conserva la imagen en disco tras 'terraform destroy'
}

# 3. Contenedor Servidor S3 + Interfaz Web Filer
resource "docker_container" "minio" {
  name         = "${var.environment}-s3-storage"
  image        = docker_image.minio.image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  # Arranca SeaweedFS en modo monolítico ligero:
  # - API compatible con AWS S3 en el puerto interno 9000 (para Flask/boto3)
  # - Consola web Filer en el puerto interno 8888 (para inspección visual)
  command = [
    "server",
    "-dir=/data",
    "-master.volumeSizeLimitMB=100",
    "-filer",
    "-filer.port=8888",
    "-s3",
    "-s3.port=9000"
  ]

  # Puerto API S3 expuesto al host (9000 en DEV, 9010 en PRO)
  ports {
    internal = 9000
    external = var.api_port
  }

  # Puerto Consola Web Filer expuesto al host (9001 en DEV, 9011 en PRO)
  ports {
    internal = 8888
    external = var.console_port
  }

  # Conectado únicamente a la red aislada de su entorno (pokedex_dev_net / pokedex_pro_net)
  networks_advanced {
    name = var.network_name
  }

  # Monta el volumen persistente en /data donde SeaweedFS almacena buckets y bloques
  volumes {
    container_path = "/data"
    volume_name    = docker_volume.minio_data.name
  }
}