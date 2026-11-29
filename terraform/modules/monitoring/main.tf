# ==============================================================================
# MÓDULO MONITORING — terraform/modules/monitoring/main.tf
# ==============================================================================
# Despliega la pila completa de observabilidad centralizada (solo cuando
# enable_monitoring = true en PRO, pero captura métricas y logs de DEV y PRO):
#   0. Dos redes dedicadas (plano interno aislado + plano de salida controlada).
#   1. cAdvisor: lee métricas de CPU, RAM y red directamente del kernel Linux.
#   2. Prometheus: recolecta métricas cada 5s y evalúa reglas de alerta.
#   3. Loki: base de datos centralizada de logs.
#   4. Grafana Alloy: lee logs de todos los contenedores vía docker.sock.
#   5. Grafana: paneles visuales unificados con auto-provisioning IaC.
#   6. Alertmanager: envía notificaciones críticas al Webhook de Discord.

# 0. Redes aisladas para Observabilidad (Segmentación de tráfico)
# Plano interno (internal = true): sin salida a Internet ni acceso desde las apps.
resource "docker_network" "monitoring_internal" {
  count    = var.enable_monitoring ? 1 : 0
  name     = "${var.environment}_monitoring_net"
  internal = true
}

# Plano de salida controlada: solo se conectan los servicios que necesitan
# salir al exterior (Alertmanager -> Discord) o publicar interfaz (Grafana/Prometheus).
resource "docker_network" "monitoring_egress" {
  count = var.enable_monitoring ? 1 : 0
  name  = "${var.environment}_monitoring_egress"
}

# 1. cAdvisor (Solo accesible en red interna de monitorización, sin puertos externos)
resource "docker_image" "cadvisor" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "gcr.io/cadvisor/cadvisor:v0.49.1"
  keep_locally = true
}

resource "docker_container" "cadvisor" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-cadvisor"
  image        = docker_image.cadvisor[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"
  privileged   = true                   # Necesario para inspeccionar cgroups del kernel sin bloqueos
  command      = ["--docker_only=true"] # Filtra procesos del sistema y mide solo contenedores Docker

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }

  # Montajes de sistema del host para leer uso real de CPU, RAM, disco y red por contenedor
  volumes {
    container_path = "/rootfs"
    host_path      = "/"
    read_only      = true
  }
  volumes {
    container_path = "/var/run"
    host_path      = "/var/run"
  }
  volumes {
    container_path = "/sys"
    host_path      = "/sys"
    read_only      = true
  }
  volumes {
    container_path = "/var/lib/docker"
    host_path      = "/var/lib/docker"
    read_only      = true
  }
}

# 2. Prometheus (Aislado de las apps y accesible solo desde 127.0.0.1:9090 en local)
resource "docker_image" "prometheus" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "prom/prometheus:v2.53.0"
  keep_locally = true
}

resource "docker_container" "prometheus" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-prometheus"
  image        = docker_image.prometheus[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  # Seguridad: enlazar a 127.0.0.1 impide que otros equipos de la red accedan a
  # Prometheus (que no tiene login nativo), permitiendo consultarlo solo en local.
  ports {
    ip       = "127.0.0.1"
    internal = 9090
    external = 9090
  }

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }
  networks_advanced {
    name = docker_network.monitoring_egress[0].name
  }

  # Inyección en solo lectura de la configuración de scraping y las reglas de alerta
  volumes {
    container_path = "/etc/prometheus/prometheus.yml"
    host_path      = abspath("${path.module}/../../../config/prometheus/prometheus.yml")
    read_only      = true
  }
  volumes {
    container_path = "/etc/prometheus/alert_rules.yml"
    host_path      = abspath("${path.module}/../../../config/prometheus/alert_rules.yml")
    read_only      = true
  }

  depends_on = [docker_container.cadvisor]
}

# 3. Loki (Almacén central de logs; solo accesible por Alloy y Grafana en red interna)
resource "docker_image" "loki" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "grafana/loki:3.1.0"
  keep_locally = true
}

resource "docker_container" "loki" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-loki"
  image        = docker_image.loki[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"
  command      = ["-config.file=/etc/loki/local-config.yaml"]

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }

  volumes {
    container_path = "/etc/loki/local-config.yaml"
    host_path      = abspath("${path.module}/../../../config/loki/loki-config.yml")
    read_only      = true
  }
}

# 4. Grafana Alloy (Recolector de logs; lee docker.sock en solo lectura y envía a Loki)
resource "docker_image" "alloy" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "grafana/alloy:v1.3.1"
  keep_locally = true
}

resource "docker_container" "alloy" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-alloy"
  image        = docker_image.alloy[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"
  user         = "root" # Permiso necesario para leer /var/run/docker.sock en Linux
  command      = ["run", "--server.http.listen-addr=0.0.0.0:12345", "--storage.path=/var/lib/alloy/data", "/etc/alloy/config.alloy"]

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }

  volumes {
    container_path = "/etc/alloy/config.alloy"
    host_path      = abspath("${path.module}/../../../config/alloy/config.alloy")
    read_only      = true
  }
  # Montaje en solo lectura del socket de Docker para capturar stdout/stderr de DEV y PRO
  volumes {
    container_path = "/var/run/docker.sock"
    host_path      = "/var/run/docker.sock"
    read_only      = true
  }

  depends_on = [docker_container.loki]
}

# 5. Grafana (Único portal visual con autenticación usuario/contraseña)
resource "docker_image" "grafana" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "grafana/grafana:11.1.0"
  keep_locally = true
}

resource "docker_container" "grafana" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-grafana"
  image        = docker_image.grafana[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  env = [
    "GF_SECURITY_ADMIN_USER=admin",
    "GF_SECURITY_ADMIN_PASSWORD=admin",
    "GF_USERS_ALLOW_SIGN_UP=false" # Desactiva el registro público de nuevos usuarios
  ]

  ports {
    internal = 3000
    external = 3000
  }

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }
  networks_advanced {
    name = docker_network.monitoring_egress[0].name
  }

  # Provisioning IaC: registra Prometheus y Loki como datasources y carga el dashboard
  # JSON automáticamente al arrancar, sin configuración manual tras un 'destroy'.
  volumes {
    container_path = "/etc/grafana/provisioning"
    host_path      = abspath("${path.module}/../../../config/grafana/provisioning")
    read_only      = true
  }
  volumes {
    container_path = "/var/lib/grafana/dashboards"
    host_path      = abspath("${path.module}/../../../config/grafana/dashboards")
    read_only      = true
  }

  depends_on = [docker_container.prometheus, docker_container.loki]
}

# 6. Alertmanager (Sin puertos entrantes; recibe alertas internas y notifica a Discord)
# Genera alertmanager_pro.yml al vuelo inyectando el webhook secreto desde secret.auto.tfvars.
resource "local_file" "alertmanager_conf" {
  count = var.enable_monitoring ? 1 : 0
  content = templatefile("${path.module}/../../../config/alertmanager/alertmanager.yml.tftpl", {
    discord_webhook_url = var.discord_webhook_url
  })
  filename        = "${path.module}/../../.terraform/alertmanager_${var.environment}.yml"
  file_permission = "0644"
}

resource "docker_image" "alertmanager" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "prom/alertmanager:v0.27.0"
  keep_locally = true
}

resource "docker_container" "alertmanager" {
  count        = var.enable_monitoring ? 1 : 0
  name         = "${var.environment}-alertmanager"
  image        = docker_image.alertmanager[0].image_id
  restart      = "unless-stopped"
  network_mode = "bridge"

  networks_advanced {
    name = docker_network.monitoring_internal[0].name
  }
  networks_advanced {
    name = docker_network.monitoring_egress[0].name
  }

  volumes {
    container_path = "/etc/alertmanager/alertmanager.yml"
    host_path      = abspath(local_file.alertmanager_conf[0].filename)
    read_only      = true
  }

  depends_on = [docker_container.prometheus]
}