{{/* URL do SonarQube: valor explícito ou sonarqube.<clusterDomain> */}}
{{- define "cicd.sonarqubeUrl" -}}
{{- .Values.sonarqube.hostUrl | default (printf "http://sonarqube.%s" .Values.clusterDomain) -}}
{{- end -}}

{{/* Mirror Maven: valor explícito ou Nexus em nexus.<clusterDomain> */}}
{{- define "cicd.mavenMirrorUrl" -}}
{{- .Values.maven.mirrorUrl | default (printf "http://nexus.%s/repository/maven-public/" .Values.clusterDomain) -}}
{{- end -}}

{{/* Host da Route de um EventListener: <nome>-<namespace>.<clusterDomain> */}}
{{- define "cicd.routeHost" -}}
{{- printf "%s-%s.%s" .name .root.Release.Namespace .root.Values.clusterDomain -}}
{{- end -}}
