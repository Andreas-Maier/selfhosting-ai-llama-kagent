output "release_name" {
  description = "Helm release name for the NVIDIA Device Plugin."
  value       = helm_release.nvidia_device_plugin.name
}
