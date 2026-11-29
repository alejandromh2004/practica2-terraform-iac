# ==============================================================================
# ARCHIVO RAÍZ (ORQUESTADOR PRINCIPAL) — terraform/main.tf
# ==============================================================================
# Terraform solo lee directamente los archivos .tf de esta carpeta raíz.
# Aquí no creamos contenedores directamente: conectamos los 5 módulos
# reutilizables pasándoles los valores del entorno activo (dev o pro).

terraform {
  required_version = ">= 1.0.0"

  # Declaramos el provider de Docker (es de terceros, por eso indicamos source;
  # sin esto Terraform buscaría erróneamente hashicorp/docker).
  required_providers {
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.0.2"
    }
  }
}

# Inicializa el cliente Docker usando el socket local (/var/run/docker.sock)
provider "docker" {}

# Variables locales calculadas: capturamos el nombre del workspace activo ("dev" o "pro")
# para usarlo como prefijo en todos los recursos y evitar colisiones entre entornos.
locals {
  env = terraform.workspace
}

# 1. Red privada aislada exclusiva para cada entorno (pokedex_dev_net / pokedex_pro_net)
module "net" {
  source      = "./modules/network"
  environment = local.env
}

# 2. Capa de datos: PostgreSQL (siempre) + Redis (condicional: true en PRO, false en DEV)
module "db" {
  source       = "./modules/database"
  environment  = local.env
  network_name = module.net.network_name # Dependencia implícita: espera a que exista la red
  db_name      = var.db_name
  db_user      = var.db_user
  db_password  = var.db_password
  enable_redis = var.enable_redis
}

# 3. Almacenamiento de objetos compatible con AWS S3 (SeaweedFS) para archivos estáticos
module "storage" {
  source         = "./modules/storage"
  environment    = local.env
  network_name   = module.net.network_name
  api_port       = var.minio_api_port
  console_port   = var.minio_console_port
  minio_user     = var.minio_user
  minio_password = var.minio_password
  bucket_name    = var.bucket_name
}

# 4. Capa web: N réplicas Flask stateless + Balanceador de carga dinámico Nginx
module "webapp" {
  source        = "./modules/webapp"
  environment   = local.env
  network_name  = module.net.network_name
  app_replicas  = var.app_replicas
  external_port = var.external_port

  # Conectamos directamente los outputs de 'db' y 'storage': así Terraform deduce
  # solo el orden de creación (grafo de dependencias) sin necesitar depends_on manual.
  db_host     = module.db.db_host
  db_name     = var.db_name
  db_user     = var.db_user
  db_password = var.db_password
  redis_host  = module.db.redis_host

  minio_endpoint   = module.storage.minio_endpoint
  minio_access_key = var.minio_user
  minio_secret_key = var.minio_password
  minio_bucket     = module.storage.bucket_name
  minio_public_url = "http://localhost:${var.minio_api_port}"
}

# 5. Observabilidad centralizada (cAdvisor, Prometheus, Grafana, Loki, Alloy, Alertmanager)
# Solo se despliega cuando enable_monitoring = true (PRO), pero vigila DEV y PRO a la vez.
module "monitoring" {
  source              = "./modules/monitoring"
  environment         = local.env
  network_name        = module.net.network_name
  enable_monitoring   = var.enable_monitoring
  discord_webhook_url = var.discord_webhook_url
}