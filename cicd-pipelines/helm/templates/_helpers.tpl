{{/* URL do SonarQube: valor explícito ou sonarqube.<clusterDomain> */}}
{{- define "cicd.sonarqubeUrl" -}}
{{- .Values.sonarqube.hostUrl | default (printf "http://sonarqube.%s" .Values.clusterDomain) -}}
{{- end -}}

{{/* Maven mirror: explicit value or Maven Central */}}
{{- define "cicd.mavenMirrorUrl" -}}
{{- .Values.maven.mirrorUrl | default "https://repo.maven.apache.org/maven2/" -}}
{{- end -}}

{{/* Registry the pipelines push the images to: explicit value or Quay at quay.<clusterDomain> */}}
{{- define "cicd.imageRegistry" -}}
{{- .Values.imageRegistry.host | default (printf "quay.%s" .Values.clusterDomain) -}}
{{- end -}}

{{/* Host da Route de um EventListener: <nome>-<namespace>.<clusterDomain> */}}
{{- define "cicd.routeHost" -}}
{{- printf "%s-%s.%s" .name .root.Release.Namespace .root.Values.clusterDomain -}}
{{- end -}}
