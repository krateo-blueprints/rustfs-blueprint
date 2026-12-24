{{/*
The unsafe combinations a JSON schema cannot express over the open upstream passthrough. Included from every
template that matters, so a render that would deploy something unsafe fails instead.
*/}}
{{- define "rfbp.guards" -}}
{{- $r := .Values.rustfs -}}
{{- $k := $r.config.rustfs.kms -}}
{{- if $r.mode.standalone.enabled -}}{{- fail "rustfs.mode.standalone.enabled is not supported: distributed mode only" -}}{{- end -}}
{{- if lt (int $r.replicaCount) 4 -}}{{- fail "rustfs.replicaCount must be at least 4" -}}{{- end -}}
{{- if not $r.fullnameOverride -}}{{- fail "rustfs.fullnameOverride must be set" -}}{{- end -}}
{{- if not $r.secret.existingSecret -}}{{- fail "rustfs.secret.existingSecret must name the root credential Secret (generated in-cluster when bootstrap.rootSecret.generate is true)" -}}{{- end -}}
{{- if or $r.secret.rustfs.access_key $r.secret.rustfs.secret_key $r.secret.allowInsecureDefaults -}}{{- fail "rustfs.secret.rustfs.* and rustfs.secret.allowInsecureDefaults are refused: the root credential never comes from values" -}}{{- end -}}
{{- if $r.ingress.enabled -}}{{- fail "rustfs.ingress.enabled is refused: the store is reached in-cluster only" -}}{{- end -}}
{{- if $r.gatewayApi.enabled -}}{{- fail "rustfs.gatewayApi.enabled is refused: the store is reached in-cluster only" -}}{{- end -}}
{{- if ne (toString $r.config.rustfs.console_enable) "false" -}}{{- fail "rustfs.config.rustfs.console_enable must be \"false\": the console stays closed" -}}{{- end -}}
{{- if not $k.enabled -}}{{- fail "rustfs.config.rustfs.kms.enabled must be true: buckets are encrypted with SSE-KMS" -}}{{- end -}}
{{- if ne $k.vault.vault_backend "vault-transit" -}}{{- fail "rustfs.config.rustfs.kms.vault.vault_backend must be vault-transit" -}}{{- end -}}
{{- if $k.vault.vault_token -}}{{- fail "rustfs.config.rustfs.kms.vault.vault_token is refused: authenticate with Kubernetes auth (RUSTFS_KMS_VAULT_KUBERNETES_ROLE)" -}}{{- end -}}
{{- if not (hasPrefix "https://" (default "" $k.vault.vault_address)) -}}{{- fail "rustfs.config.rustfs.kms.vault.vault_address must be an https:// OpenBao address" -}}{{- end -}}
{{- if not $k.vault.default_key -}}{{- fail "rustfs.config.rustfs.kms.vault.default_key must name the Transit key" -}}{{- end -}}
{{- $role := "" -}}
{{- $timeout := "" -}}
{{- range $r.extraEnv -}}{{- if eq .name "RUSTFS_KMS_TIMEOUT_SECS" -}}{{- $timeout = toString (default "" .value) -}}{{- end -}}{{- if eq .name "RUSTFS_KMS_VAULT_KUBERNETES_ROLE" -}}{{- $role = default "" .value -}}{{- end -}}{{- if eq .name "RUSTFS_S3_STACK" -}}{{- fail "RUSTFS_S3_STACK must not be set (not even empty): RustFS 1.1.0 refuses to start with it" -}}{{- end -}}{{- if eq .name "RUSTFS_KMS_VAULT_TOKEN" -}}{{- fail "RUSTFS_KMS_VAULT_TOKEN in extraEnv is refused" -}}{{- end -}}{{- end -}}
{{- if not $role -}}{{- fail "rustfs.extraEnv must set RUSTFS_KMS_VAULT_KUBERNETES_ROLE to the OpenBao consumer role" -}}{{- end -}}
{{- if not (regexMatch "^([1-9]|[12][0-9]|30)$" $timeout) -}}{{- fail "rustfs.extraEnv must set RUSTFS_KMS_TIMEOUT_SECS to 1-30 seconds (5 is the tested value): setting extraEnv replaces the whole default list, and without it encrypted requests can fail for up to 30 s each time the login to OpenBao reaches its maximum lifetime" -}}{{- end -}}
{{- if not $r.storageclass.name -}}{{- fail "rustfs.storageclass.name must be set: the chart creates that StorageClass" -}}{{- end -}}
{{- if $.Values.networkPolicy.enabled -}}
{{- if not $.Values.networkPolicy.egress.dns -}}{{- fail "networkPolicy.egress.dns is empty: the store pods could not resolve each other. Set the cluster DNS address blocks, or set networkPolicy.enabled=false" -}}{{- end -}}
{{- if not $.Values.networkPolicy.egress.openbao -}}{{- fail "networkPolicy.egress.openbao is empty: the store could not reach OpenBao. Set the OpenBao address blocks, or set networkPolicy.enabled=false" -}}{{- end -}}
{{- end -}}
{{- $names := dict -}}
{{- range .Values.buckets -}}
{{- if hasKey $names .name -}}{{- fail (printf "bucket %s is declared twice" .name) -}}{{- end -}}{{- $_ := set $names .name true -}}
{{- if and .objectLock.days .objectLock.years -}}{{- fail (printf "bucket %s: objectLock takes days or years, not both" .name) -}}{{- end -}}
{{- if not (or .objectLock.days .objectLock.years) -}}{{- fail (printf "bucket %s: objectLock needs days or years" .name) -}}{{- end -}}
{{- end -}}
{{- $ids := dict -}}
{{- range .Values.identities -}}
{{- if hasKey $ids .name -}}{{- fail (printf "identity %s is declared twice" .name) -}}{{- end -}}{{- $_ := set $ids .name true -}}
{{- end -}}
{{- end -}}
