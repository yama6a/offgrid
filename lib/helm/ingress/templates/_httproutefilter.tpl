{{/* Answers the blockedPaths rules of the HTTPRoute. Argument: the per-host dict. */}}
{{- define "ingress.httproutefilter" -}}
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: HTTPRouteFilter
metadata:
  name: {{ include "ingress.hostName" . }}
  namespace: {{ include "ingress.gatewayNamespace" . }}
spec:
  directResponse:
    statusCode: 404
{{- end -}}
