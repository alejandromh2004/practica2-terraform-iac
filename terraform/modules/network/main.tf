# ==============================================================================
# MÓDULO NETWORK — terraform/modules/network/main.tf
# ==============================================================================
# Crea una red virtual privada y aislada para cada entorno (pokedex_dev_net
# y pokedex_pro_net). Garantiza que los contenedores de DEV y PRO nunca
# puedan verse ni interferir entre sí, aunque compartan el mismo host.

resource "docker_network" "net" {
  # Nombre dinámico según el workspace activo ("pokedex_dev_net" o "pokedex_pro_net").
  # Se omite 'driver = "bridge"' porque ya es el valor por defecto en Docker.
  name = "pokedex_${var.environment}_net"
}