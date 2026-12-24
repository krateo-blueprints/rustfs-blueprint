{{/* Names and labels. The upstream chart is configured with fullnameOverride, so its object names are fixed. */}}
{{- define "rfbp.fullname" -}}
{{- required "rustfs.fullnameOverride must be set: the wrapper derives the upstream object names from it" .Values.rustfs.fullnameOverride -}}
{{- end -}}

{{- define "rfbp.rootSecret" -}}
{{- required "rustfs.secret.existingSecret must name the root credential Secret" .Values.rustfs.secret.existingSecret -}}
{{- end -}}

{{/* The upstream selector labels of the server pods (rustfs.selectorLabels, name defaults to the chart name). */}}
{{- define "rfbp.serverSelector" -}}
app.kubernetes.io/name: {{ default "rustfs" .Values.rustfs.nameOverride }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "rfbp.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: rustfs-blueprint
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end -}}

{{- define "rfbp.s3Endpoint" -}}
http://{{ include "rfbp.fullname" . }}-svc.{{ .Release.Namespace }}.svc.cluster.local:9000
{{- end -}}

{{- define "rfbp.toolsImage" -}}
{{- $i := .Values.bootstrap.toolsImage -}}
{{- printf "%s/%s:%s%s" $i.registry $i.repository $i.tag (ternary (printf "@%s" $i.digest) "" (ne (default "" $i.digest) "")) -}}
{{- end -}}

{{/* The server image exactly as the upstream chart builds it, so the bootstrap runs the same bytes (it bundles rc). */}}
{{- define "rfbp.serverImage" -}}
{{- printf "%s:%s" .Values.rustfs.image.rustfs.repository (required "rustfs.image.rustfs.tag must be set (pin it by digest)" .Values.rustfs.image.rustfs.tag) -}}
{{- end -}}

{{/* Object-level and list-level actions (the schema enum lists both kinds). */}}
{{- define "rfbp.listActions" -}}s3:ListBucket s3:ListBucketVersions{{- end -}}

{{/* The default SSE-KMS key id. */}}
{{- define "rfbp.kmsKey" -}}
{{- .Values.rustfs.config.rustfs.kms.vault.default_key -}}
{{- end -}}

{{/*
policy JSON of one identity (passed as the identity dict). Object actions get the object resources, list actions
the bucket resources, one statement per bucket entry so that a listPrefix becomes its own s3:prefix condition.
A statement with object actions and no objects, or list actions and no buckets, is refused: it would grant nothing
and hide the mistake.
*/}}
{{- define "rfbp.policy" -}}
{{- $list := splitList " " (include "rfbp.listActions" .) -}}
{{- $out := list -}}
{{- $id := .name -}}
{{- range $i, $st := .statements -}}
{{- $oa := list -}}{{- $la := list -}}
{{- range $st.actions -}}{{- if has . $list -}}{{- $la = append $la . -}}{{- else -}}{{- $oa = append $oa . -}}{{- end -}}{{- end -}}
{{- if and $oa (not $st.objects) -}}{{- fail (printf "identity %s statement %d: object actions %v need `objects`" $id $i $oa) -}}{{- end -}}
{{- if and $la (not $st.buckets) -}}{{- fail (printf "identity %s statement %d: list actions %v need `buckets`" $id $i $la) -}}{{- end -}}
{{- if and $st.objects (not $oa) -}}{{- fail (printf "identity %s statement %d: `objects` given but no object action" $id $i) -}}{{- end -}}
{{- if and $st.buckets (not $la) -}}{{- fail (printf "identity %s statement %d: `buckets` given but no list action" $id $i) -}}{{- end -}}
{{- if $oa -}}
{{- $res := list -}}
{{- range $st.objects -}}{{- $res = append $res (printf "arn:aws:s3:::%s/%s*" .bucket (default "" .prefix)) -}}{{- end -}}
{{- $out = append $out (dict "Effect" "Allow" "Action" $oa "Resource" $res) -}}
{{- end -}}
{{- range $st.buckets -}}
{{- $s := dict "Effect" "Allow" "Action" $la "Resource" (list (printf "arn:aws:s3:::%s" .bucket)) -}}
{{- if .listPrefix -}}{{- $_ := set $s "Condition" (dict "StringLike" (dict "s3:prefix" (list (printf "%s*" .listPrefix)))) -}}{{- end -}}
{{- $out = append $out $s -}}
{{- end -}}
{{- end -}}
{{- dict "Version" "2012-10-17" "Statement" $out | toJson -}}
{{- end -}}

{{/* The pod's own API credentials, projected like the kubelet does, and mounted only where they are needed. */}}
{{- define "rfbp.kubeApiVolume" -}}
name: kube-api-access
projected:
  defaultMode: 292
  sources:
    - serviceAccountToken: {path: token, expirationSeconds: 3600}
    - configMap: {name: kube-root-ca.crt, items: [{key: ca.crt, path: ca.crt}]}
    - downwardAPI: {items: [{path: namespace, fieldRef: {apiVersion: v1, fieldPath: metadata.namespace}}]}
{{- end -}}

{{- define "rfbp.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
capabilities: {drop: [ALL]}
{{- end -}}

{{/* The pod spec of the bootstrap Job and CronJob. */}}
{{- define "rfbp.bootstrapPod" -}}
{{- $fn := include "rfbp.fullname" . -}}
serviceAccountName: {{ $fn }}-bootstrap
automountServiceAccountToken: false
restartPolicy: OnFailure
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  seccompProfile: {type: RuntimeDefault}
initContainers:
  # Gets or creates the identity Secrets. Holds the API token; does NOT hold the root credential.
  - name: identity-secrets
    image: {{ include "rfbp.toolsImage" . | quote }}
    imagePullPolicy: {{ .Values.bootstrap.toolsImage.pullPolicy }}
    command: [sh, /config/identity-secrets.sh]
    env:
      - {name: ENDPOINT, value: {{ include "rfbp.s3Endpoint" . | quote }}}
      - {name: HOME, value: /tmp}
    securityContext:
      {{- include "rfbp.containerSecurity" . | nindent 6 }}
    {{- with .Values.bootstrap.resources }}
    resources:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    volumeMounts:
      - {name: config, mountPath: /config, readOnly: true}
      - {name: work, mountPath: /work}
      - {name: tmp, mountPath: /tmp}
      - {name: kube-api-access, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true}
containers:
  # Holds the root credential; has no API token. Runs the rc CLI bundled in the server image.
  - name: reconcile
    image: {{ include "rfbp.serverImage" . | quote }}
    imagePullPolicy: {{ .Values.rustfs.image.rustfs.pullPolicy | default "IfNotPresent" }}
    command: [/bin/sh, /config/reconcile.sh]
    env:
      - {name: ENDPOINT_HOST, value: "{{ $fn }}-svc.{{ .Release.Namespace }}.svc.cluster.local:9000"}
      - {name: WAIT, value: {{ .Values.bootstrap.waitTimeoutSeconds | quote }}}
      - {name: HOME, value: /tmp}
    securityContext:
      {{- include "rfbp.containerSecurity" . | nindent 6 }}
    {{- with .Values.bootstrap.resources }}
    resources:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    volumeMounts:
      - {name: config, mountPath: /config, readOnly: true}
      - {name: work, mountPath: /work, readOnly: true}
      - {name: tmp, mountPath: /tmp}
      - {name: priv, mountPath: /priv}
      - {name: root-secret, mountPath: /root-secret, readOnly: true}
volumes:
  - name: config
    configMap: {name: {{ $fn }}-bootstrap, defaultMode: 365}
  - name: work
    emptyDir: {medium: Memory, sizeLimit: 8Mi}
  - name: tmp
    emptyDir: {sizeLimit: 32Mi}
  # the credential files rc and curl read (mode 0600, memory backed, gone with the pod)
  - name: priv
    emptyDir: {medium: Memory, sizeLimit: 4Mi}
  # the root credential as FILES, never as environment: 0440 with the pod's fsGroup, so only this container's group reads it
  - name: root-secret
    secret: {secretName: {{ include "rfbp.rootSecret" . | quote }}, defaultMode: 288}
  - {{- include "rfbp.kubeApiVolume" . | nindent 4 }}
{{- end -}}
