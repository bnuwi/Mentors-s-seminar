{{/* ============================================================
Шаблон к заданию 4. Скелет чарта: _helpers.tpl
------------------------------------------------------------
Именованные шаблоны: имя релиза и стандартные метки.
Их подключают все остальные шаблоны через include.
============================================================ */}}

{{/* Имя чарта */}}
{{- define "calc.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Полное имя объектов: релиз-чарт (calc-dev-calc) */}}
{{- define "calc.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "calc.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Метки-селекторы: стабильны между апгрейдами */}}
{{- define "calc.selectorLabels" -}}
app.kubernetes.io/name: {{ include "calc.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Полный набор меток */}}
{{- define "calc.labels" -}}
{{ include "calc.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
