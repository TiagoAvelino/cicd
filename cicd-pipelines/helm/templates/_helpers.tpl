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

{{/* Subjects RBAC a partir de manualApproval.approvers ("group:<nome>" ou usuário) */}}
{{- define "cicd.approverSubjects" -}}
{{- range .Values.manualApproval.approvers }}
{{- if hasPrefix "group:" . }}
- kind: Group
  apiGroup: rbac.authorization.k8s.io
  name: {{ trimPrefix "group:" . }}
{{- else }}
- kind: User
  apiGroup: rbac.authorization.k8s.io
  name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{/* Task de aprovação manual (Manual Approval Gate) antes de alterar o GitOps */}}
{{- define "cicd.manualApprovalTask" -}}
- name: manual-approval
  when:
    - input: '$(params.ENVIRONMENT_TO_DEPLOY)'
      operator: in
      values: {{ .Values.manualApproval.environments | toJson }}
  taskRef:
    apiVersion: openshift-pipelines.org/v1alpha1
    kind: ApprovalTask
  params:
    - name: approvers
      value: {{ .Values.manualApproval.approvers | toJson }}
    - name: numberOfApprovalsRequired
      value: {{ .Values.manualApproval.numberOfApprovalsRequired | quote }}
    - name: description
      value: 'Deploy de $(params.APP_NAME) ($(params.APP_SOURCE_REPO_COMMIT_HASH)) em $(params.ENVIRONMENT_TO_DEPLOY)'
  timeout: {{ .Values.manualApproval.timeout }}
  runAfter:
    - build-image
{{- end -}}
