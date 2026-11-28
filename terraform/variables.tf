variable "extra_ssh_cidrs" {
  description = "Additional CIDRs (e.g. office/VPN, \"1.2.3.4/32\") allowed to SSH to the bastion, besides the IP running Terraform."
  type        = list(string)
  default     = []
}
