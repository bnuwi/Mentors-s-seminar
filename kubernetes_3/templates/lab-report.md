# Отчёт по лабораторной работе № 3
## «Kubernetes. Надёжность и ресурсы»

**Студент:** Мельникова Виктория Леонидовна
**Группа:** МИНДА251
**Дата:** 06.12.2026

---

## Задание 0. Проверка окружения

```
$ kubectl get nodes
NAME       STATUS   ROLES           AGE   VERSION
minikube   Ready    control-plane   74m   v1.37.0

$ docker build -t calc-app:v3 app/ && minikube image load calc-app:v3
$ minikube addons enable metrics-server
* The 'metrics-server' addon is enabled
$ kubectl create namespace demo
namespace/demo created

$ minikube image ls | grep calc-app
docker.io/library/calc-app:v3
docker.io/library/calc-app:v2
docker.io/library/calc-app:v1

$ kubectl top node
NAME       CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)
minikube   136m         1%       1342Mi          8%
```
Перед началом удален namespace `demo` и `final` из блока 2 - всё оттуда
воспроизводится из манифестов `kubernetes_2`.

## Задание 1. Деплой без проб

Манифест - [deployment-v3.yaml](deployment-v3.yaml) (1 реплика, `calc-app:v3`,
`imagePullPolicy: Never`, порт 5000, проб нет).

До краха:
```
$ curl http://localhost:5000/config
{"app_name":"calc-app","app_version":"1","hostname":"calc-app-848db7f554-cr6dd","pid":1,"startup_delay":0}
$ kubectl get pods -n demo -o wide
NAME                        READY   STATUS    RESTARTS   AGE   IP             NODE
calc-app-848db7f554-cr6dd   1/1     Running   0          10s   10.244.0.208   minikube
```

После `curl /crash` (ответа нет: `curl: (52) Empty reply from server` - процесс
умер посреди запроса):
```
$ curl http://localhost:5000/config
{"app_name":"calc-app","app_version":"1","hostname":"calc-app-848db7f554-cr6dd","pid":1,"startup_delay":0}

$ kubectl get pods -n demo -o wide
NAME                        READY   STATUS    RESTARTS     AGE   IP             NODE
calc-app-848db7f554-cr6dd   1/1     Running   1 (1s ago)   11s   10.244.0.208   minikube

$ kubectl describe pod -l app=calc-app -n demo
    Last State:     Terminated
      Reason:       Error
      Exit Code:    1
    Restart Count:  1
```
`pid` до и после один и тот же - `1`. Это не значит, что процесс не менялся: у
контейнера своё пространство PID, и любой новый процесс в новом контейнере снова
получает PID 1. Что контейнер действительно новый, видно по его ID:
```
current:  containerd://9fa40fe9a1913f6e3ee0703a611596b99d758802de34ca204f05a878383d13df
previous: containerd://d08b028a1e10b0c038f51e8044bd69fde6cd6a7b87a73171a9d069089d0e292a
started: 2026-12-06T13:43:18Z  prev finished: 2026-12-06T13:43:17Z
```

1. **Кто перезапустил приложение?** **kubelet**. Имя пода не изменилось
   (`calc-app-848db7f554-cr6dd`), значит ReplicaSet новый под не создавал - он
   вообще не заметил проблемы, под всё время существовал. Внутри пода kubelet
   увидел, что процесс контейнера завершился с кодом 1, и по `restartPolicy: Always`
   (значение по умолчанию у подов Deployment) запустил контейнер заново - счётчик
   RESTARTS стал 1. Deployment/ReplicaSet пересоздают под, только если исчез сам
   под.
2. **Изменился ли IP пода?** Нет, `10.244.0.208` до и после. IP принадлежит поду
   (его сетевому пространству, которое держит pause-контейнер), а не контейнеру
   приложения. Перезапустился только контейнер, под остался тем же - и сеть тоже.

## Задание 2. Зависание: процесс жив, приложение - нет

```
$ curl http://localhost:5000/hang
{"hang":true,"note":"/health теперь не отвечает"}
$ curl --max-time 5 http://localhost:5000/health
curl: (28) Operation timed out after 5039 milliseconds with 0 bytes received
$ curl --max-time 5 "http://localhost:5000/calc?op=add&a=2&b=2"
{"app":"calc-app","result":4.0}
$ kubectl get pods -n demo
NAME                        READY   STATUS    RESTARTS      AGE
calc-app-848db7f554-cr6dd   1/1     Running   1 (15s ago)   25s
```
`Running`, `1/1`, рестарты не растут. В этой имитации зависает только
`/health`, а `/calc` продолжает отвечать - Flask запущен с `threaded=True`, и
каждый запрос обрабатывается в своём потоке. 

1. **Почему Kubernetes считает под здоровым?** Без проб kubelet знает только одно:
   работает ли процесс контейнера. Процесс жив (он просто спит в `time.sleep(300)`
   внутри обработчика), значит контейнер `Running`. А `READY 1/1` без
   readiness-пробы ставится сразу после старта контейнера и больше не
   перепроверяется. Что приложение внутри не отвечает, кластер не знает.
2. **Будет ли Service отправлять трафик на этот под?** Да. В Endpoints попадают
   поды в состоянии Ready, а этот под формально Ready. Пользователи, которых
   балансировщик отправит на этот под, будут получать таймауты.
3. **Чего не хватает?** **Проб (probes)**: liveness-проба, которая регулярно
   стучится в `/health` и при зависании перезапускает контейнер, и
   readiness-проба, которая убирает неготовый под из Endpoints.

## Задание 3. Liveness probe

Манифест - [deployment-liveness.yaml](deployment-liveness.yaml):
`httpGet /health:5000`, `initialDelaySeconds: 3`, `periodSeconds: 5`,
`timeoutSeconds: 2`, `failureThreshold: 3`.

`curl /hang` в 16:44:16, рестарт замечен в 16:45:05 (через 49 с):
```
$ kubectl get pods -n demo -w
NAME                        READY   STATUS    RESTARTS     AGE
calc-app-5789585f9b-fjv2t   1/1     Running   0            34s
calc-app-5789585f9b-fjv2t   1/1     Running   1 (0s ago)   83s

$ kubectl describe pod -l app=calc-app -n demo | grep -A10 Events
  Type     Reason     Age                From     Message
  Normal   Scheduled  84s                default-scheduler  Successfully assigned demo/calc-app-5789585f9b-fjv2t to minikube
  Warning  Unhealthy  34s (x3 over 44s)  kubelet  Liveness probe failed: Get "http://10.244.0.209:5000/health": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
  Normal   Killing    34s                kubelet  Container calc-app failed liveness probe, will be restarted
  Normal   Pulled     1s (x2 over 83s)   kubelet  Container image "calc-app:v3" already present on machine ...
  Normal   Created    1s (x2 over 83s)   kubelet  Container created
  Normal   Started    1s (x2 over 83s)   kubelet  Container started
```

1. **Почему не мгновенно, а через десятки секунд?** Из двух частей:
   - **обнаружение, ~15 с**: проба ходит раз в `periodSeconds: 5` и ждёт ответа
     `timeoutSeconds: 2`; одной неудачи мало, нужно `failureThreshold: 3` подряд.
     В событиях - `x3 over 44s ... 34s`, т.е. три провала за ~10-15 с, и сразу
     `Killing`;
   - **остановка, ~30 с**: после `Killing` до нового `Started` прошло ещё ~33 с.
     kubelet сначала шлёт SIGTERM и ждёт `terminationGracePeriodSeconds`
     (по умолчанию 30 с). Python-процесс с PID 1 без своего обработчика SIGTERM
     сигнал игнорирует (у PID 1 ядро не применяет действие по умолчанию), поэтому
     контейнер умирает только от SIGKILL по истечении 30 с.

2. **Решено ли зависание?** Нет, liveness восстанавливает доступность, но не устраняет причину
   Если баг воспроизводится каждый час, под будет каждый час зависать и перезапускаться
   каждый раз ~15 с запросы к нему висят, а все запросы "в полете" и состояние теряются.
   RESTARTS будет медленно расти.

## Задание 4. Ловушка liveness

Путь пробы `/health` → `/healthz`:
```
$ kubectl get pods -n demo -w
calc-app-6bf7c8cffb-6hhhp   1/1     Running             0            1s
calc-app-6bf7c8cffb-6hhhp   1/1     Running             1 (0s ago)   51s
calc-app-6bf7c8cffb-6hhhp   1/1     Running             2 (0s ago)   99s
calc-app-6bf7c8cffb-6hhhp   1/1     Running             3 (0s ago)   2m29s
calc-app-6bf7c8cffb-6hhhp   1/1     Running             4 (0s ago)   3m17s
calc-app-6bf7c8cffb-6hhhp   1/1     Running             5 (0s ago)   4m7s
calc-app-6bf7c8cffb-6hhhp   0/1     CrashLoopBackOff    5 (1s ago)   4m56s

$ kubectl describe pod -l app=calc-app -n demo | grep -B2 -A10 Events
  Warning  Unhealthy  43s (x18 over 4m57s)  kubelet  Liveness probe failed: HTTP probe failed with statuscode: 404
  Normal   Killing    43s (x6 over 4m47s)   kubelet  Container calc-app failed liveness probe, will be restarted
  Warning  BackOff    9s (x2 over 10s)      kubelet  Back-off restarting failed container calc-app in pod calc-app-6bf7c8cffb-6hhhp_demo(...)
```

1. **Что отвечает приложение на `GET /healthz` и как это трактует проба?**
   Маршрута нет - Flask отвечает `404 Not Found`. HTTP-проба считает успехом
   только коды 200-399, всё остальное - провал. Три 404 подряд - kubelet убивает
   контейнер, и так каждые ~50с (15с на три провала + 30с grace period). После
   нескольких рестартов включается экспоненциальная пауза - `CrashLoopBackOff`.
2. **Почему хуже, чем без пробы?** Без пробы приложение просто работало бы. С
   неправильной пробой кластер **сам** убивает полностью здоровое приложение,
   причём все реплики одинаково (у всех одна и та же проба) - собственными
   руками устроенный отказ. Пока идёт back-off, под `0/1` и не обслуживает
   трафик вообще. Плюс шум: алерты на рестарты, потерянные запросы в момент
   kill, и всё выглядит как падение, хотя виноват манифест.

Починка - вернуть `/health`; через 47с наблюдения рестартов нет:
```
NAME                        READY   STATUS    RESTARTS   AGE
calc-app-5789585f9b-64dxb   1/1     Running   0          47s
```

**Какие тайминги для `/health` веб-приложения?** Например:
```yaml
livenessProbe:
  httpGet: {path: /health, port: 5000}
  periodSeconds: 10
  timeoutSeconds: 3
  failureThreshold: 3        # ~30с устойчивой неработоспособности до рестарта
```
плюс `startupProbe` на время старта (вместо большого `initialDelaySeconds`).
Логика: liveness должна срабатывать на **устойчивое** зависание, а не на
медленный ответ под нагрузкой. `failureThreshold: 1, periodSeconds: 1` означает
"одна секунда задержки = рестарт": под нагрузкой ответы замедляются, поды
начинают перезапускаться пачкой, оставшиеся получают ещё больше нагрузки и
тоже падают - каскадный отказ. Сам `/health` должен быть дешёвым и не
проверять внешние зависимости (БД, другие сервисы). Лучше перезапустить на
30с позже, чем перезапускать здоровые поды.

## Задание 5. Readiness probe

Манифесты - [deployment-readiness.yaml](deployment-readiness.yaml) (2 реплики,
liveness `/health` + readiness `httpGet /ready:5000`, `initialDelaySeconds: 2`,
`periodSeconds: 5`) и [service.yaml](service.yaml) (`calc-service`, ClusterIP,
80 → 5000).

До:
```
$ kubectl get endpoints calc-service -n demo
NAME           ENDPOINTS                             AGE
calc-service   10.244.0.214:5000,10.244.0.215:5000   12s
```

`curl /ready/off` на поде `calc-app-56b89777c5-jtb9q`:
```
$ kubectl get pods -n demo -o wide
NAME                        READY   STATUS    RESTARTS   AGE   IP
calc-app-56b89777c5-jtb9q   0/1     Running   0          62s   10.244.0.214
calc-app-56b89777c5-vdbkf   1/1     Running   0          56s   10.244.0.215

$ kubectl get endpoints calc-service -n demo
NAME           ENDPOINTS           AGE
calc-service   10.244.0.215:5000   62s

$ kubectl get endpointslices -n demo ...
10.244.0.214 ready=false
10.244.0.215 ready=true

$ kubectl describe pod calc-app-56b89777c5-jtb9q -n demo
    Restart Count:  0
    Readiness:      http-get http://:5000/ready delay=2s timeout=1s period=5s successThreshold=1 failureThreshold=3
  Warning  Unhealthy  0s (x5 over 18s)  kubelet  Readiness probe failed: HTTP probe failed with statuscode: 503
```

После `curl /ready/on`:
```
$ kubectl get endpoints calc-service -n demo
NAME           ENDPOINTS                             AGE
calc-service   10.244.0.214:5000,10.244.0.215:5000   72s
```

1. **Чем реакция отличается?** Провал **liveness** → kubelet **перезапускает
   контейнер** ("процесс сломан, лечим рестартом"). Провал **readiness** → под
   **убирается из Endpoints** всех сервисов, но продолжает работать
   ("сейчас не присылайте трафик"). Readiness не перезапускает, потому что
   неготовность бывает временной и нормальной: приложение греет кэш, ждёт
   зависимость, перегружено. Рестарт тут только навредит - выкинет прогретый
   кэш и начнёт всё заново. Когда под снова ответит 200, он сам вернётся в
   Endpoints (видно выше).
2. **Пример: жив, но трафик принимать не должен:**
   - при старте грузит большой кэш/модель в память, на запросы ответить пока
     не может;
   - потеряно соединение с БД - процесс работает, но все запросы закончатся
     ошибкой, пока пул не переподключится;
   - идут миграции схемы БД / прогрев JIT;
   - под перегружен (очередь запросов полна) и временно отдаёт 503, чтобы
     балансировщик разгрузил его на соседей;
   - graceful shutdown: под дорабатывает текущие запросы, но новых не берёт.
3. **Почему liveness не должна проверять БД, а readiness - может?** Если упала
   БД, рестарт приложения её не поднимет. Liveness с проверкой БД перезапустит
   **все** поды одновременно (у всех одна и та же БД) - к отказу БД добавится
   массовый рестарт приложения, потеря кэшей и шквал переподключений к только что
   поднявшейся базе. Readiness при недоступной БД просто уберёт поды из
   балансировки - поды не трогаются, и как только БД вернётся, они сами снова
   станут Ready.

## Задание 6. Readiness и обновление без простоя

`STARTUP_DELAY: "10"` - приложение стартует 10с. Цикл запросов запускался
не через `kubectl port-forward svc/...`, а отдельным подом внутри кластера:
port-forward к сервису на самом деле привязывается к **одному** поду и рвётся,
когда этот под удаляют, - то есть мерил бы не Service, а свою собственную
поломку. Под с curl ходит в `http://calc-service` - так же, как настоящий клиент:
```
kubectl run loop -n demo --image=curlimages/curl --restart=Never -- sh -c \
  'while true; do r=$(curl -s --max-time 2 http://calc-service/config | grep -o "\"app_version\":\"[^\"]*\""); echo "$(date +%T) ${r:-ERROR}"; sleep 0.5; done'
```

**Шаг 2 - обновление 1 → 2 с readiness** (apply в 13:53:12, rollout завершён в
13:53:37). Ошибок **0**, версии чередуются:
```
13:53:24 "app_version":"1"
13:53:28 "app_version":"2"
13:53:28 "app_version":"2"
13:53:29 "app_version":"2"
13:53:29 "app_version":"1"
13:53:30 "app_version":"2"
13:53:31 "app_version":"1"
13:53:31 "app_version":"2"
...
13:53:37 "app_version":"2"
13:53:37 "app_version":"1"
13:53:38 "app_version":"2"
13:53:39 "app_version":"2"
```
Сводка по всему логу: 35×v1, затем вперемешку v1/v2, в конце только v2;
`grep -c ERROR` → `0`.

**Шаг 3 - обновление 2 → 3 без readiness** (блок закомментирован; apply в
13:53:48, rollout "завершён" уже в 13:53:49):
```
13:53:48 "app_version":"2"
13:53:49 "app_version":"2"
13:53:49 "app_version":"2"
13:53:50 ERROR(curl rc=1)
13:53:50 ERROR(curl rc=1)
13:53:51 ERROR(curl rc=1)
...
13:54:00 ERROR(curl rc=1)
13:54:01 ERROR(curl rc=1)
13:54:01 "app_version":"3"
13:54:02 "app_version":"3"
```
18 ошибок подряд - **полный простой ~11 секунд** (13:53:50 → 13:54:01), ровно
время `STARTUP_DELAY` нового пода.

1. **Почему без readiness под сразу «готов»?** Если readiness-пробы нет,
   kubelet считает контейнер Ready, как только он запустился (процесс
   стартовал). Что приложение внутри ещё 10с спит и порт не слушает, кластер
   не проверяет. Deployment видит "новый под Ready" и тут же гасит старый, а
   Service сразу отправляет трафик на под, который отвечает
   `connection refused`. Отсюда и rollout за 1с, и 11с ошибок.
2. **Что даёт обновление без простоя при медленном старте?**
   readiness-проба + `strategy.rollingUpdate` с `maxUnavailable: 0` (и
   `maxSurge >= 1`): новый под поднимается **сверх** нужного числа, старый
   удаляется только после того, как новый прошёл readiness. Плюс >= 2 реплик,
   а для медленного старта - startupProbe, чтобы liveness не убила новый под
   во время запуска. В идеале ещё graceful shutdown (обработка SIGTERM) и
   `preStop`-пауза, чтобы под успел выйти из Endpoints до остановки.
3. **Почему важно вернуть readiness до задания 12?** В задании 12 настраивается
   `maxUnavailable: 0`, и вся гарантия "готовых подов не меньше N" держится на
   том, **когда** под считается готовым. Без readiness "готов" = "процесс
   запущен", и стратегия превращается в фикцию - опыт с выкаткой показал бы,
   что всё хорошо, хотя пользователи видели бы ошибки. 

## Задание 7. Startup probe

**Шаг 1.** `STARTUP_DELAY: "60"`, liveness `initialDelaySeconds: 5`,
`periodSeconds: 5`, `failureThreshold: 3`:
```
$ kubectl get pods -n demo -w
calc-app-5fd98fd985-wbk4s   0/1     Running             0            1s
calc-app-5fd98fd985-wbk4s   0/1     Running             1 (0s ago)   56s
calc-app-5fd98fd985-wbk4s   0/1     Running             2 (0s ago)   104s
calc-app-5fd98fd985-wbk4s   0/1     Running             3 (0s ago)   2m34s

$ kubectl describe pod calc-app-5fd98fd985-wbk4s -n demo
  Warning  Unhealthy  96s (x6 over 2m34s)   kubelet  Liveness probe failed: Get "http://10.244.0.225:5000/health": dial tcp 10.244.0.225:5000: connect: connection refused
  Warning  Unhealthy  63s (x19 over 2m41s)  kubelet  Readiness probe failed: Get "http://10.244.0.225:5000/ready": dial tcp ...: connect: connection refused
  Normal   Killing    46s (x3 over 2m24s)   kubelet  Container calc-app failed liveness probe, will be restarted
```
Под никогда не становится Ready: на 20-й секунде liveness его убивает, и всё
сначала. При этом rolling update не дал устроить простой: две старые реплики
(версия 3) продолжали работать, rollout просто завис.

**Шаг 2.** [deployment-startup.yaml](deployment-startup.yaml): `startupProbe`
`httpGet /health:5000`, `periodSeconds: 5`, `failureThreshold: 30` (до 150 с на
старт), liveness без initialDelay. apply в 16:57:51, Ready в 16:59:02:
```
calc-app-566b8bb4f8-rnsfk   0/1     Running             0             1s
calc-app-566b8bb4f8-rnsfk   0/1     Running             0             71s
calc-app-566b8bb4f8-rnsfk   1/1     Running             0             71s

$ kubectl get events ... (этот под)
Warning   Unhealthy   12      Startup probe failed: Get "http://10.244.0.226:5000/health": dial tcp ...: connect: connection refused
$ kubectl describe pod ...
    Restart Count:  0
    Liveness:       http-get http://:5000/health delay=0s timeout=2s period=5s successThreshold=1 failureThreshold=3
    Startup:        http-get http://:5000/health delay=0s timeout=1s period=5s successThreshold=1 failureThreshold=30
```
12 неудачных startup-проверок из 30 допустимых, рестартов 0, через 71с - Ready.

1. **Почему `initialDelaySeconds: 90` у liveness - плохое решение?** Это
   задержка **только первой** проверки, и она одинакова для каждого старта:
   - приложение, которое стартует за 5с, всё равно 90с не проверяется; если
     оно зависнет сразу после старта - 90с никто этого не заметит;
   - если же старт однажды займёт 95с (холодный кэш, медленный диск), liveness
     всё равно убьёт под - запас фиксированный;
   - и это смешивает две разные задачи в одной пробе.

   startupProbe решает это гибко: она проверяет часто и **заканчивается, как
   только приложение поднялось** - быстрый старт не ждёт, медленный получает до
   `period × failureThreshold` секунд. После неё liveness работает с короткими
   таймингами и реагирует на зависание за ~15с.
2. **Кто проверяет под после успеха startupProbe?** startupProbe после первого
   успеха больше не выполняется. Дальше kubelet гоняет **liveness**
   (перезапуск при зависании) и **readiness** (включение/исключение из
   Endpoints) - до этого момента они были отключены.
3. Возвращаем `STARTUP_DELAY: "0"` в `deployment-startup.yaml` (apply, под Ready за
   несколько секунд). **Параметры startupProbe для старта 5-10с:**
   ```yaml
   startupProbe:
     httpGet: {path: /health, port: 5000}
     periodSeconds: 2
     failureThreshold: 15      # до 30с - запас x3 к типичному старту
   ```
   Частая проверка (2с) - под становится доступен почти сразу после старта, а
   30с бюджета хватает на медленный старт под нагрузкой, но не держат вечно
   приложение, которое действительно не поднимается.

## Задание 8. Requests и limits

Манифест - [deployment-resources.yaml](deployment-resources.yaml):
`requests: cpu 100m / memory 64Mi`, `limits: cpu 500m / memory 128Mi`.

```
$ kubectl describe pod -l app=calc-app -n demo | grep "QoS Class"
QoS Class:                   Burstable

$ kubectl describe node | grep -A6 "Allocated resources"
Allocated resources:
  (Total limits may be over 100 percent, i.e., overcommitted.)
  Resource           Requests    Limits
  --------           --------    ------
  cpu                1150m (9%)  600m (5%)
  memory             574Mi (3%)  348Mi (2%)

Non-terminated Pods:
  Namespace     Name                                CPU Requests  CPU Limits  Memory Requests  Memory Limits
  demo          calc-app-765b9b6c9f-hx2mr           100m (0%)     500m (4%)   64Mi (0%)        128Mi (0%)
  ingress-nginx ingress-nginx-controller-...        100m (0%)     0 (0%)      90Mi (0%)        0 (0%)
  kube-system   kube-apiserver-minikube             250m (2%)     0 (0%)      0 (0%)           0 (0%)
  ...

$ kubectl top pod -n demo
NAME                        CPU(cores)   MEMORY(bytes)
calc-app-765b9b6c9f-hx2mr   4m           21Mi
```
В "Allocated resources" наш под - это 100m из 1150m и 64Mi из 574Mi: учитывается
бронь, а не фактическое потребление.

1. **`requests.cpu: "10"`.** Сначала меняется только requests - манифест не
   прошёл валидацию API:
   ```
   The Deployment "calc-app" is invalid: spec.template.spec.containers[0].resources.requests:
   Invalid value: "10": must be less than or equal to cpu limit of 500m
   ```
   requests не может быть больше limits. Подняла и limits вместе с requests.
   На этом узле 12 CPU, поэтому 10 ядер **поместились** (узел занят на 92%):
   ```
   calc-app-8648448b7-lmg6l    1/1     Running   0   2s
     Normal  Scheduled  2s  default-scheduler  Successfully assigned demo/calc-app-8648448b7-lmg6l to minikube
     cpu                11150m (92%)  10600m (88%)
   ```
   Чтобы увидеть то, что задумано на 2-ядерном minikube, было поставлено `"20"`:
   ```
   calc-app-69f8565d67-5q97h   0/1     Pending   0   23s
     Warning  FailedScheduling  23s  default-scheduler  0/1 nodes are available: 1 Insufficient cpu.
              preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
   ```
   Под навсегда остаётся `Pending`: ни на одном узле нет 20 свободных
   (незабронированных) ядер. Старый под при этом продолжал работать - rolling
   update не убирает старую версию, пока новая не готова. Вернули `100m`.
2. **requests vs limits для планировщика.** Планировщик смотрит **только на
   requests**: под ставится на узел, если `allocatable − сумма requests уже
   стоящих подов >= requests нового`. Фактическая загрузка и limits при этом не
   учитываются (сумма limits может быть больше 100% - "overcommitted", это видно
   в выводе). **limits** - это потолок, который соблюдает уже не планировщик, а
   kubelet/ядро (cgroups) во время работы: CPU сверх лимита душится, память
   сверх лимита - OOMKill.
3. **Почему `top` показывает меньше requests - и это нормально?** requests -
   это бронь «на пиковую/типичную нагрузку», а не текущее потребление. Сейчас
   калькулятор простаивает (4m CPU, 21Mi), но под нагрузкой ему нужно больше, и
   бронь гарантирует, что эти ресурсы на узле будут. Нормально, когда потребление
   в простое ниже requests; плохо, когда оно **постоянно** сильно ниже (бронь
   раздута - узлы "заняты" пустотой, см. задание 14) или постоянно выше
   (под живёт за чужой счёт и первым пострадает при нехватке).

## Задание 9. OOMKilled

`limits.memory: "64Mi"`, затем `curl "/mem?mb=100"`:
```
$ curl "http://localhost:5000/mem?mb=100"
curl: (52) Empty reply from server

$ kubectl get pods -n demo
NAME                        READY   STATUS    RESTARTS     AGE
calc-app-5dd7968448-vkxvm   1/1     Running   1 (4s ago)   45s

$ kubectl describe pod -l app=calc-app -n demo | grep -E "Last State|Reason|Exit Code" -A2
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
      Started:      Sun, 06 Dec 2026 17:02:01 +0300
      Finished:     Sun, 06 Dec 2026 17:02:41 +0300

$ kubectl get pod -l app=calc-app -n demo -o jsonpath='{.items[0].status.containerStatuses[0].lastState}'
{"terminated":{"containerID":"containerd://99f73f61e459...","exitCode":137,"finishedAt":"2026-12-06T14:02:41Z","reason":"OOMKilled","startedAt":"2026-12-06T14:02:01Z"}}
```
И в журнале ядра узла (`minikube ssh -- sudo dmesg`):
```
Memory cgroup out of memory: Killed process 165587 (python) total-vm:291168kB, anon-rss:64000kB, file-rss:12032kB, ... oom_score_adj:996
Tasks in /docker/.../kubepods-burstable.slice/kubepods-burstable-pod5e887259_....slice/cri-containerd-99f73f61e459....scope are going to be killed due to memory.oom.group set
```

1. **OOMKilled и код 137.** 137 = 128 + 9: процесс завершён сигналом 9
   (SIGKILL). `OOMKilled` - контейнер убит за превышение лимита памяти
   (Out Of Memory). Убил **ядро Linux**: `limits.memory` превращается в
   `memory.max` cgroup контейнера, и когда процесс пытается выделить память
   сверх этого, OOM killer ядра убивает его (строка `Memory cgroup out of memory`
   в dmesg). Kubernetes только задал границу в cgroup, а потом увидел результат и
   записал причину в статус; перезапустил контейнер уже kubelet по
   `restartPolicy`.
2. **Почему память нельзя «задросселировать»?** CPU - ресурс, который
   измеряется временем: процессу можно просто не дать процессор на часть
   времени, он поработает медленнее, но ничего не потеряет. Память так не
   работает: уже выделенную память нельзя отдать попозже - данные лежат в
   ней. Если процесс просит больше, чем можно, вариантов два: отказать (а
   большинство программ к этому не готовы) или освободить память, убив
   процесс. Swap в Kubernetes по умолчанию отключён, поэтому остаётся kill.
3. **Как подобрать memory limit?** Снять реальное потребление под типичной и
   пиковой нагрузкой (`kubectl top pod`, а лучше историю в Prometheus - max/p99
   `container_memory_working_set_bytes` за несколько дней, включая пики
   трафика, тяжёлые запросы, ночные задачи), и поставить limit с запасом
   ~20-50% над пиком, requests - около типичного значения. Учитывать
   особенности рантайма (JVM heap + off-heap, кэши), следить за алертами на
   OOMKilled и рост памяти (утечки), пересматривать после изменений кода.

Возвращаем `limits.memory: "128Mi"` - под стабилен, рестартов нет.

## Задание 10. CPU throttling

Эндпоинт `/cpu?sec=5` крутит цикл ровно 5 секунд **по настенным часам**
(`while time.time() - t0 < sec`), поэтому время ответа от лимита почти не
зависит - меняется объём работы, которую процесс успел сделать за эти 5с
(поле `iterations`). Замеры:

| `limits.cpu` | `time curl /cpu?sec=5` | iterations | `cpu.max` в cgroup |
|---|---|---|---|
| `500m` | `real 0m5.019s` | **44 022 882** | `50000 100000` |
| `100m` | `real 0m5.011s` | **8 229 549** | `10000 100000` |

При 100m за то же время сделано в ~5,3 раза меньше работы: любая
вычислительная задача фиксированного объёма шла бы в ~5 раз дольше. Счётчики
cgroup подтверждают throttling (после запроса на 100m):
```
$ kubectl exec deployment/calc-app -n demo -- cat /sys/fs/cgroup/cpu.stat
nr_periods 102
nr_throttled 64
throttled_usec 5139182
```
Из 102 периодов по 100мс процесс был задушен в 64, суммарно ~5,1с ожидания.
`kubectl top` под длительной нагрузкой упирается ровно в лимит:
```
limits.cpu 100m:   calc-app-56cc798467-x9rtq   90m    21Mi
limits.cpu 500m:   calc-app-765b9b6c9f-4fc94   459m   21Mi
```
RESTARTS остался `0` - в отличие от задания 9 под не убивали.

1. **Почему при превышении CPU-лимита под не убивают?** CPU - сжимаемый
   ресурс. Лимит реализован через CFS quota: `cpu.max = 10000 100000` значит
   "не больше 10 мс процессорного времени на каждые 100 мс". Израсходовал
   квоту - процесс снимают с процессора до начала следующего периода. Ничего
   не теряется и не ломается, программа просто идёт медленнее. Убивать не за
   что.
2. **Throttling vs медленный код.** Признак throttling: `kubectl top pod`
   показывает потребление CPU **вплотную к limits** (90m при лимите 100m), а
   `nr_throttled`/`throttled_usec` в `cpu.stat` (или метрика
   `container_cpu_cfs_throttled_periods_total` в Prometheus) быстро растут.
   Если же приложение тормозит, а CPU далеко от лимита - дело в коде,
   блокировках, ожидании БД/сети, GC.
3. **Ставить ли CPU limits?** После эксперимента склоняюсь к позиции "CPU
   requests - всегда, CPU limits - осторожно". Даже на 500m однопоточный
   цикл троттлился (52 из 85 периодов), хотя на узле простаивали 11 ядер:
   лимит отнимает ресурсы, которые никому не нужны, и даёт рост задержек.
   Справедливое деление CPU при конкуренции и так обеспечивают requests
   (через `cpu.weight`). Лимиты оправданы для изоляции "шумных соседей" в
   общих/мультиарендных кластерах, для батчей, для предсказуемых бенчмарков и
   для QoS Guaranteed. Memory limits, наоборот, нужны всегда.

Возвпащаем `limits.cpu: "500m"`.

## Задание 11. QoS-классы

Манифесты - [qos/](qos/): `pod-guaranteed.yaml` (requests = limits = 100m/64Mi),
`pod-burstable.yaml` (100m/64Mi → 500m/128Mi), `pod-besteffort.yaml` (без
resources).
```
$ for p in qos-guaranteed qos-burstable qos-besteffort; do echo -n "$p -> "; kubectl get pod $p -n demo -o jsonpath='{.status.qosClass}'; echo; done
qos-guaranteed -> Guaranteed
qos-burstable -> Burstable
qos-besteffort -> BestEffort
```
Как это видит ядро (`cat /proc/1/oom_score_adj` в каждом поде):
```
qos-guaranteed -> -997
qos-burstable -> 996
qos-besteffort -> 1000
```
Чем выше значение, тем раньше процесс выберет OOM killer ядра. У Burstable оно
считается как `1000 − 1000 × memory.request / память узла` (у нас 64Mi из
~15 ГиБ → 996).

1. **Что гарантируется Guaranteed?** Что под получит ровно столько ресурсов,
   сколько заказал, и у него их не заберут: под планируется только туда, где
   эта бронь целиком есть, его потребление не может превысить бронь
   (requests = limits), поэтому он никогда не "живёт в долг". При нехватке
   ресурсов на узле его выселяют последним, а OOM killer узла почти не трогает
   (`oom_score_adj -997`). Плюс с политикой CPU manager `static` такой под
   (с целым числом ядер) получает эксклюзивные ядра. Гарантия не означает
   бессмертие: превысит свой memory limit - всё равно OOMKilled.
2. **Порядок выселения при нехватке памяти:** первым **BestEffort** (ничего не
   бронировал - любое потребление сверх нуля "в долг"), затем **Burstable**
   (в первую очередь те, кто сильнее всего превысил свои requests),
   последним **Guaranteed** (только если сами системные процессы не помещаются).
   kubelet выбирает жертву по тому, насколько под превысил свои requests, и по
   priority.
3. **Выбор класса:**
   - **(а) база данных - Guaranteed:** состояние, кэши в памяти, долгий
     прогрев; выселение или OOM-убийство самые дорогие, нужна предсказуемая
     производительность;
   - **(б) веб-фронт - Burstable:** requests под типичную нагрузку, limits
     с запасом на пики; реплик много и они без состояния, потерю одной
     переживёт балансировка, а лишние ресурсы в пике пригодятся;
   - **(в) разовый батч - BestEffort (или Burstable с маленьким requests):**
     может использовать свободные ресурсы кластера, когда они есть, и его не
     жалко выселить и перезапустить - результат не срочный.

после: `kubectl delete -f qos/`.

## Задание 12. Стратегии обновления и rollback

В [deployment-resources.yaml](deployment-resources.yaml) добавлено
`strategy: RollingUpdate, maxSurge: 1, maxUnavailable: 0`, `replicas: 3`.

Выкатка `APP_VERSION: "4"`:
```
$ kubectl get pods -n demo -w
calc-app-765b9b6c9f-4fc94   1/1     Running             0          2m54s
calc-app-765b9b6c9f-hr66r   1/1     Running             0          33s
calc-app-765b9b6c9f-zjqsq   1/1     Running             0          33s
calc-app-7795646b68-b7ljc   0/1     Pending             0          0s       ← 4-й под (surge)
calc-app-7795646b68-b7ljc   0/1     ContainerCreating   0          0s
calc-app-7795646b68-b7ljc   0/1     Running             0          1s
calc-app-7795646b68-b7ljc   1/1     Running             0          6s       ← стал Ready
calc-app-765b9b6c9f-hr66r   1/1     Terminating         0          39s      ← только теперь гасится старый
calc-app-7795646b68-xvglp   0/1     Pending             0          0s
...
calc-app-7795646b68-xvglp   1/1     Running             0          1s
calc-app-765b9b6c9f-zjqsq   1/1     Terminating         0          40s
calc-app-7795646b68-2fh7m   0/1     Pending             0          0s
...
calc-app-7795646b68-2fh7m   1/1     Running             0          1s
calc-app-765b9b6c9f-4fc94   1/1     Terminating         0          3m2s

$ kubectl get deploy calc-app -n demo -w
NAME       READY   UP-TO-DATE   AVAILABLE
calc-app   3/3     0            3
calc-app   3/3     1            3
calc-app   4/3     1            4
calc-app   3/3     1            3
calc-app   3/3     2            3
calc-app   4/3     2            4
calc-app   3/3     2            3
calc-app   3/3     3            3
calc-app   4/3     3            4
calc-app   3/3     3            3
```
READY ни разу не опускался ниже 3 - каждый шаг "+1 новый Ready → −1 старый".

История и откат:
```
$ kubectl rollout history deployment/calc-app -n demo
REVISION  CHANGE-CAUSE
...
19        <none>
20        APP_VERSION=3, requests/limits
21        APP_VERSION=4

$ kubectl rollout undo deployment/calc-app -n demo
deployment.apps/calc-app rolled back
$ kubectl rollout history deployment/calc-app -n demo
...
21        APP_VERSION=4
22        APP_VERSION=3, requests/limits

$ curl http://localhost:5000/config
{"app_name":"calc-app","app_version":"3","hostname":"calc-app-765b9b6c9f-rslkk","pid":1,"startup_delay":0}
```
Ревизии 8-19 - предыдущие изменения шаблона за блок (без аннотации); более
ранние уже удалены, потому что Deployment хранит только 10 старых ReplicaSet
(`revisionHistoryLimit: 10`).
Откат не возвращает "ревизию 20", а создаёт новую ревизию 22 с тем же шаблоном,
ReplicaSet при этом переиспользуется старый (`765b9b6c9f`).

**Recreate**, `APP_VERSION: "5"`:
```
$ kubectl get pods -n demo -w
calc-app-7795646b68-kvkn2   1/1     Terminating   0          44s
calc-app-7795646b68-xk4lc   1/1     Terminating   0          42s
calc-app-7795646b68-k4d46   1/1     Terminating   0          41s
calc-app-7795646b68-kvkn2   0/1     Error         0          77s
calc-app-7795646b68-xk4lc   0/1     Error         0          75s
calc-app-7795646b68-k4d46   0/1     Error         0          75s
calc-app-7569f54bd5-lf467   0/1     Pending       0          0s     ← новые - только после смерти всех старых
calc-app-7569f54bd5-7gtgb   0/1     Pending       0          0s
calc-app-7569f54bd5-6qd7s   0/1     Pending       0          0s
...
calc-app-7569f54bd5-7gtgb   1/1     Running       0          0s

$ kubectl get deploy calc-app -n demo -w
calc-app   3/3     0            3
calc-app   0/3     0            0      ← простой
...
calc-app   0/3     3            0
calc-app   1/3     3            1
calc-app   2/3     3            2
calc-app   3/3     3            3
```
Простой ~33 с (`0/3`) даже без `STARTUP_DELAY`: старые поды завершаются только
по SIGKILL после 30 с grace period (Flask игнорирует SIGTERM), а Recreate
ждёт их полной смерти.

1. **Почему `maxUnavailable: 0` бессмысленен без readiness?** Стратегия
   обещает "не меньше N **готовых** подов". Без readiness под готов сразу после
   запуска процесса (задание 6), поэтому контроллер с чистой совестью гасит
   старый под, пока новый ещё не может отвечать. Формально правило соблюдено,
   а пользователи видят ошибки.
2. **Когда Recreate оправдан?**
   - две версии не могут работать одновременно: несовместимые миграции схемы
     БД, разный формат данных/протокола;
   - приложение держит эксклюзивный ресурс: `ReadWriteOnce`-том, лицензию на
     один экземпляр, лидерство/singleton-воркер, порт на hostNetwork;
   - ресурсов на surge нет (нельзя поднять лишний под);
   - dev/stage-окружение, где простой не важен, а «смесь версий» мешает
     отладке.
3. **Что вернёт `rollout undo` дважды подряд?** Второй undo откатывает первый -
   версия возвращается обратно. `undo` без `--to-revision` всегда идёт на
   **предыдущую** ревизию, а после первого отката предыдущей становится та, с
   которой ушли. Проверено:
   ```
   $ kubectl rollout undo deployment/calc-app -n demo
   22        APP_VERSION=3, requests/limits
   23        APP_VERSION=4
   $ curl http://localhost:5000/config
   {"app_name":"calc-app","app_version":"4",...}
   ```
   Двойной undo - это переключатель между двумя последними версиями, а не
   на две назад. Для отката дальше нужен `--to-revision=N`.

Возвращаем `RollingUpdate` (в файле осталась версия `"5"`). kubectl также
предупреждает, что `rollout undo` не обновляет аннотацию
`last-applied-configuration` - в проде правильнее откатывать коммитом в git и
`kubectl apply`, иначе следующий apply уже откатит откат.

## Задание 13. HPA

[deployment-resources.yaml](deployment-resources.yaml) - `replicas: 1`,
`requests.cpu: 100m`; [hpa.yaml](hpa.yaml) - цель `Deployment/calc-app`,
min 1, max 5, `averageUtilization: 50`.
```
$ kubectl get hpa -n demo
NAME       REFERENCE             TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
calc-app   Deployment/calc-app   cpu: 1%/50%   1         5         1          0s
```
Нагрузку (4 параллельных цикла `curl /cpu?sec=5`) запускалась подом внутри
кластера через `http://calc-service`: через port-forward вся нагрузка шла бы в
один под, и новые реплики HPA стояли бы без дела. Старт в 17:12:50:
```
$ kubectl get hpa -n demo -w
NAME       REFERENCE             TARGETS         MINPODS   MAXPODS   REPLICAS   AGE
calc-app   Deployment/calc-app   cpu: 1%/50%     1         5         1          10s
calc-app   Deployment/calc-app   cpu: 294%/50%   1         5         1          65s
calc-app   Deployment/calc-app   cpu: 294%/50%   1         5         4          80s
calc-app   Deployment/calc-app   cpu: 294%/50%   1         5         5          98s
calc-app   Deployment/calc-app   cpu: 289%/50%   1         5         5          2m11s

$ kubectl get pods -n demo
calc-app-7569f54bd5-7gtgb   1/1     Running   0          3m28s
calc-app-7569f54bd5-b9jlv   1/1     Running   0          52s
calc-app-7569f54bd5-gk5qm   1/1     Running   0          67s
calc-app-7569f54bd5-gnz9p   1/1     Running   0          67s
calc-app-7569f54bd5-vz6l4   1/1     Running   0          67s

$ kubectl top pod -n demo
calc-app-7569f54bd5-7gtgb   289m         21Mi
calc-app-7569f54bd5-b9jlv   252m         21Mi
calc-app-7569f54bd5-gk5qm   191m         21Mi
calc-app-7569f54bd5-gnz9p   354m         21Mi

$ kubectl describe hpa calc-app -n demo
  Normal  SuccessfulRescale  74s  horizontal-pod-autoscaler  New size: 4; reason: cpu resource utilization (percentage of request) above target
  Normal  SuccessfulRescale  59s  horizontal-pod-autoscaler  New size: 5; reason: cpu resource utilization (percentage of request) above target
```
На пике **REPLICAS = 5** (максимум). 294% = под потреблял ~294m при requests
100m; HPA посчитал `ceil(1 × 294 / 50) = 6` и упёрся в `maxReplicas: 5`.

Снятие нагрузки в 17:15:41:
```
calc-app   Deployment/calc-app   cpu: 349%/50%   1   5   5   3m16s
calc-app   Deployment/calc-app   cpu: 8%/50%     1   5   5   4m22s
calc-app   Deployment/calc-app   cpu: 1%/50%     1   5   5   5m27s
calc-app   Deployment/calc-app   cpu: 1%/50%     1   5   5   9m32s
calc-app   Deployment/calc-app   cpu: 1%/50%     1   5   1   9m49s
  Normal  SuccessfulRescale  27s  horizontal-pod-autoscaler  New size: 1; reason: All metrics below target
```
Метрика упала не мгновенно, а за ~1,5мин (metrics-server усредняет по окну
и опрашивается раз в 15-60с), а реплики ушли до 1 ещё через ~5 мин - всего
через 418с после снятия нагрузки.

1. **Почему utilization от requests, а не от limits?** requests - это то,
   сколько поду "положено" и что учитывает планировщик; HPA отвечает на вопрос
   "хватает ли подам их брони". 50% от requests = "поды в среднем используют
   половину забронированного", и добавление реплик напрямую меняет картину
   планирования. limits могут быть не заданы (тогда считать не от чего), могут
   быть сильно больше requests или "бесконечными", и процент от них ничего не
   говорит о том, хватает ли кластеру ресурсов. Поэтому без `requests.cpu` HPA
   вообще не работает (`<unknown>/50%`).
2. **Почему scale down медленный?** Окно стабилизации (по умолчанию 300с):
   HPA берёт максимальную рекомендацию за последние 5 минут. Нагрузка обычно
   "пилообразная": без паузы HPA убрал бы поды в первую же тихую минуту, а при
   следующем всплеске снова добавлял бы - флаппинг. Каждый лишний цикл - это
   холодные старты, сброс кэшей, обрыв соединений при удалении подов и
   нагрузка на планировщик. Добавить под при росте нагрузки дешевле, чем
   опоздать с ним, поэтому scale up быстрый, а scale down осторожный.
3. **Кто управляет `spec.replicas`?** HPA. Под нагрузкой:
   ```
   --- scale to 1 at 17:14:59
   $ kubectl scale deployment/calc-app --replicas=1 -n demo
   17:15:04 spec.replicas=1 hpa=cpu: 289%/50% 5
   17:15:09 spec.replicas=4 hpa=cpu: 289%/50% 1
   17:15:27 spec.replicas=5 hpa=cpu: 289%/50% 4
   ```
   Ручной scale сработал на несколько секунд, потом HPA при следующей проверке
   (раз в 15с) снова выставил нужное ему значение. Вывод: при наличии HPA
   `replicas` в Deployment нельзя трогать руками, а в манифесте для GitOps
   его лучше вообще не указывать - иначе каждый `apply` будет сбивать HPA.
   Управлять масштабом надо через `minReplicas`/`maxReplicas` HPA.

## Задание 14. Инцидент: приложение флапает

Чтобы старая исправная версия не маскировала поломки (как это было в блоке 2),
были удалены HPA и Deployment и `templates/broken/` в чистый namespace.

**Шаг 1. Симптом:**
```
$ kubectl port-forward svc/calc-service 5000:80 -n demo &
$ curl http://localhost:5000/health
{"status":"ok"}                                      ← ?!
$ kubectl get pods -n demo
NAME                       READY   STATUS    RESTARTS   AGE
calc-app-8994d5759-92q4d   0/1     Running   0          31s
calc-app-8994d5759-gdzzc   0/1     Running   0          31s
calc-app-8994d5759-qncxd   0/1     Running   0          31s
$ kubectl get endpoints calc-service -n demo
NAME           ENDPOINTS   AGE
calc-service               32m
$ kubectl get deploy calc-app -n demo
calc-app   0/3     3            0           31s
```
Первая ловушка: `port-forward svc/...` вернул 200, хотя endpoints пустые.
port-forward идёт мимо Service напрямую в один под, выбранный по selector, и
readiness не учитывает. Проверка настоящего пути изнутри кластера:
```
$ kubectl run curl-test ... -- curl -sS --max-time 5 http://calc-service/health
curl: (7) Failed to connect to calc-service:80 after 1 ms: Could not connect to server
```
Итого: 3 пода, все `Running` и `0/1`, 0 endpoints, сервис недоступен.

**Шаг 2. Сверху вниз:** Service → endpoints пустые → поды есть, но не Ready →
`describe pod`:
```
    Requests:
      cpu:      1500m
    Liveness:   http-get http://:5000/healthz delay=0s timeout=2s period=5s ...
    Readiness:  http-get http://:8080/ready delay=0s timeout=1s period=5s ...
Events:
  Warning  Unhealthy  26s (x3 over 36s)  kubelet  Liveness probe failed: HTTP probe failed with statuscode: 404
  Normal   Killing    26s                kubelet  Container calc-app failed liveness probe, will be restarted
  Warning  Unhealthy  3s (x9 over 43s)   kubelet  Readiness probe failed: Get "http://10.244.0.10:8080/ready": dial tcp 10.244.0.10:8080: connect: connection refused
$ kubectl logs calc-app-8994d5759-92q4d -n demo
 * Running on http://10.244.0.10:5000
10.244.0.1 - - [06/Dec/2026 14:23:31] "GET /healthz HTTP/1.1" 404 -
10.244.0.1 - - [06/Dec/2026 14:23:36] "GET /healthz HTTP/1.1" 404 -
$ kubectl describe node | grep -A4 "Allocated resources"
  cpu                5550m (46%)  6100m (50%)
```
Приложение слушает 5000, а readiness стучится в 8080; liveness ходит на
несуществующий `/healthz`.

**Поломка A - readiness на порт 8080.** `port: 5000`:
```
NAME                       READY   STATUS    RESTARTS
calc-app-6fd9cdf4d-d6lhp   1/1     Running   0
calc-app-6fd9cdf4d-gllcv   1/1     Running   0
calc-app-6fd9cdf4d-tnxx5   1/1     Running   0
calc-service   10.244.0.13:5000,10.244.0.14:5000,10.244.0.15:5000
```
Endpoints появились - и тут картина стала ровно такой, как описал дежурный:
сервис то отвечает, то нет. Через Service изнутри кластера (5 запросов в
секунду, 110с) - `473 × 200, 1 × 000`: пока рестарты редкие, окна
недоступности короткие (Flask ещё 30с отвечает после `Killing`). Но счётчик
рестартов растёт, растёт и back-off, и поды начинают уходить в
CrashLoopBackOff **синхронно** (у всех одинаковая проба и одинаковое время
старта):
```
17:29:11 1/1/Running/5  1/1/Running/5  1/1/Running/5   | ep: 10.244.0.13 10.244.0.14 10.244.0.15
17:29:21 0/1/CrashLoopBackOff/5  0/1/CrashLoopBackOff/5  0/1/CrashLoopBackOff/5   | ep:
17:30:07 0/1/CrashLoopBackOff/5  0/1/CrashLoopBackOff/5  0/1/CrashLoopBackOff/5   | ep:
```
Минуты полного отказа, затем снова работает, и чем дальше, тем длиннее паузы.

**Поломка B - liveness на `/healthz`.** `path: /health`:
```
NAME                        READY   STATUS    RESTARTS   AGE
calc-app-65bc5f967b-88w5k   1/1     Running   0          3s
calc-app-65bc5f967b-k2gkc   1/1     Running   0          4s
calc-app-65bc5f967b-xzhrv   1/1     Running   0          6s
calc-service   10.244.0.18:5000,10.244.0.19:5000,10.244.0.20:5000
  cpu                5550m (46%)  6100m (50%)
```

**Поломка C - `requests.cpu: 1500m`** (и `limits.cpu: 2`) при фактическом
потреблении ~1m. На этом 12-ядерном узле три таких пода поместились (5550m,
46%), поэтому симптома "поды не стартуют" сразу не было - на 2-ядерном minikube
(~1 ядро свободно после системных подов) все три висели бы в `Pending` с
первой минуты. Чтобы увидеть проблему, временно до 8
реплик - то, что сделал бы HPA или любой всплеск:
```
$ kubectl scale deployment/calc-app -n demo --replicas=8
calc-app-65bc5f967b-z552t   0/1     Pending   0          16s
  Warning  FailedScheduling  16s  default-scheduler  0/1 nodes are available: 1 Insufficient cpu.
           preemption: 0/1 nodes are available: 1 No preemption victims found for incoming pod.
  cpu                11550m (96%)  14100m (117%)
```
7 подов забронировали 96% CPU узла, хотя все вместе потребляли единицы
милликор. Чинится: `requests 100m / 64Mi`, `limits 500m / 128Mi`:
```
$ kubectl apply -f broken-fixed/
NAME                        READY   STATUS    RESTARTS   AGE
calc-app-7f95f7dbbf-26smk   1/1     Running   0          2m48s
calc-app-7f95f7dbbf-f2q4d   1/1     Running   0          2m47s
calc-app-7f95f7dbbf-p2rhp   1/1     Running   0          2m46s
calc-service   10.244.0.25:5000,10.244.0.26:5000,10.244.0.27:5000
  cpu                1350m (11%)  1600m (13%)
```

**Шаг 4. Проверка** - 2 минуты запросов к `http://calc-service/health` изнутри
кластера раз в 0,5 с: `145 × 200`, ошибок нет, RESTARTS `0` у всех трёх подов.

Исправленные манифесты - [broken-fixed/](broken-fixed/) (Service был исправен,
все три поломки в [02-deployment.yaml](broken-fixed/02-deployment.yaml), помечены
комментариями).

| # | Слой | Симптом в kubectl | Причина (строка манифеста) | Почему так вёл себя кластер | Фикс |
|---|---|---|---|---|---|
| A | readiness | поды `Running 0/1`, `deploy 0/3`, `ENDPOINTS` пусто; `Readiness probe failed: dial tcp ...:8080: connect: connection refused` | `readinessProbe.httpGet.port: 8080` | приложение слушает только 5000; проба на 8080 всегда падает → ни один под не Ready → Service без endpoints, трафик некуда отправлять | `port: 5000` |
| B | liveness | RESTARTS растут, `Liveness probe failed: HTTP probe failed with statuscode: 404`, `Killing`, затем `CrashLoopBackOff` у всех подов сразу; в логах `GET /healthz 404` | `livenessProbe.httpGet.path: /healthz` | эндпоинта нет → 404 = провал → kubelet убивает здоровый контейнер каждые ~50 с; back-off растёт, поды синхронно выпадают из endpoints → "то отвечает, то нет" | `path: /health` |
| C | планирование | на узле 2 CPU - `Pending`, `FailedScheduling: Insufficient cpu`; здесь - при 8 репликах; `Allocated cpu 5550m (46%)` при `top` ~1m на под | `resources.requests.cpu: "1500m"` (и `limits.cpu: "2"`) | планировщик учитывает бронь, а не реальную загрузку; раздутые requests «съедают» узел, новым подам (HPA, rolling update с surge) места нет | `requests.cpu: "100m"`, `limits.cpu: "500m"` |

**Порядок поиска:** симптом через настоящий Service (не через port-forward) →
`get endpoints` (пусто) → `get pods` (поды есть, значит планирование сейчас не
главная беда, но `0/1` → readiness) → `describe pod` - Events сразу показали
обе пробы и requests → `logs` подтвердили 404 на `/healthz` → чинятся по одной:
сначала readiness (вернуть endpoints - "трафик хоть куда-то"), затем liveness
(остановить рестарты), затем requests.

## Задание 15. Разбор и финальный челлендж

### Часть 1. Разбор инцидента

1. **Слои диагностики и порядок.** От пользователя к железу: **доступ**
   (Service → endpoints) → **readiness** (почему поды не Ready) →
   **liveness** (почему RESTARTS растут) → **планирование/ресурсы** (хватает
   ли брони, нет ли Pending). Сверху вниз, потому что начинать надо с того, что
   видит пользователь, и каждый следующий шаг объясняет предыдущий: пустые
   endpoints → смотрим Ready подов → смотрим Events подов → смотрим узел. Чинилось
   в порядке "что сильнее всего мешает трафику".
2. **Самая неочевидная поломка** - раздутые `requests.cpu` (на этом узле она
   вообще не давала симптома, пока не отмасштабировали). Она не про "сломано",
   а про "неэффективно": всё Running, ошибок в логах нет, бронь видно только в
   `describe node`. Стреляет позже - при HPA, rolling update с surge или при
   переезде на узел поменьше. Второе место - флаппинг из-за liveness: первые
   минуты почти все запросы проходили (1 ошибка из 474), и если смотреть
   успел ли curl - можно решить, что всё хорошо. Плюс ловушка с
   port-forward, который отвечал 200 при пустых endpoints.
3. **Самые информативные сигналы:** `kubectl get endpoints`/`endpointslices`
   (сразу показывает, доходит ли трафик), `kubectl get pods` (READY и
   RESTARTS), **Events в `kubectl describe pod`** (тексты `Readiness probe
   failed ... 8080 ... connection refused` и `Liveness ... 404` фактически
   называют причину), `kubectl logs` (запросы к `/healthz` с 404),
   `kubectl describe node` → Allocated resources (раздутая бронь),
   `kubectl top pod` (сравнить с requests).

### Часть 2. Финальный челлендж

Манифест - [final.yaml](final.yaml): Namespace + Deployment (2 реплики,
`RollingUpdate maxSurge 1 / maxUnavailable 0`; startupProbe `/health` с
запасом 60 с, readiness `/ready`, liveness `/health`; requests 100m/64Mi,
limits 500m/128Mi) + Service ClusterIP + HPA (50% CPU, min 2, max 4).

```
$ kubectl delete namespace demo
$ kubectl apply -f final.yaml
namespace/demo created
deployment.apps/calc-app created
service/calc-service created
horizontalpodautoscaler.autoscaling/calc-app created
deployment "calc-app" successfully rolled out
от apply до готовности (включая метрики HPA): 85с
```

Критерии приёмки:
```
$ kubectl get pods,hpa -n demo
NAME                            READY   STATUS    RESTARTS   AGE
pod/calc-app-5c47bbbb8c-xxtcm   1/1     Running   0          85s
pod/calc-app-5c47bbbb8c-zklrg   1/1     Running   0          85s

NAME                                           REFERENCE             TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
horizontalpodautoscaler.autoscaling/calc-app   Deployment/calc-app   cpu: 1%/50%   2         4         2          85s

$ kubectl port-forward svc/calc-service 5000:80 -n demo &
$ curl http://localhost:5000/health
{"status":"ok"} [200]
$ curl http://localhost:5000/config
{"app_name":"calc-app","app_version":"1","hostname":"calc-app-5c47bbbb8c-xxtcm","pid":1,"startup_delay":0}
$ curl http://localhost:5000/hang
{"hang":true,"note":"/health теперь не отвечает"}

$ kubectl get pods -n demo -w
calc-app-5c47bbbb8c-xxtcm   1/1     Running   0            92s
calc-app-5c47bbbb8c-zklrg   1/1     Running   0            92s
calc-app-5c47bbbb8c-xxtcm   0/1     Running   1 (0s ago)   2m24s
calc-app-5c47bbbb8c-xxtcm   1/1     Running   1 (1s ago)   2m25s
вылечен через 53 с

$ kubectl get events -n demo --field-selector involvedObject.name=calc-app-5c47bbbb8c-xxtcm
Warning   Unhealthy   3   Liveness probe failed: Get "http://10.244.0.29:5000/health": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
Normal    Killing     1   Container calc-app failed liveness probe, will be restarted
Warning   Unhealthy   1   Readiness probe failed: Get "http://10.244.0.29:5000/ready": dial tcp 10.244.0.29:5000: connect: connection refused

$ kubectl run curl-test ... -- curl http://calc-service/health
{"status":"ok"} [200]
```
Подвешенный под (`xxtcm`) liveness презапущен (RESTARTS 1), второй под всё
это время обслуживал трафик, HPA держит минимум 2 реплики.

### Часть 3. Вопросы на выход

1. **liveness vs readiness по реакции кластера.** Провал liveness → kubelet
   **перезапускает контейнер**. Провал readiness → под **убирается из
   Endpoints** (трафик на него не идёт), но продолжает работать, а при
   успехе возвращается. Startup - отключает обе на время старта.
2. **OOMKilled vs throttling.** Память несжимаема: превысил `limits.memory` -
   ядро убивает процесс (SIGKILL, код 137, `OOMKilled`), контейнер
   перезапускается. CPU сжимаем: при упоре в `limits.cpu` процесс не убивают, а
   ограничивают квотой CFS - он работает медленнее (растут
   `nr_throttled`/задержки), RESTARTS не меняется.
3. **QoS: кто первый на выселение?** BestEffort (без requests/limits) →
   Burstable (requests < limits; первыми те, кто сильнее превысил requests) →
   Guaranteed (requests = limits) - последним.
4. **Что нужно для rolling update без простоя?** Readiness-проба (готовность =
   "реально отвечает"), `strategy: RollingUpdate` с `maxUnavailable: 0` и
   `maxSurge >= 1`, >= 2 реплик, startupProbe для медленного старта (чтобы
   liveness не убила новый под), достаточно свободных ресурсов (requests) для
   surge-пода, корректное завершение (обработка SIGTERM / `preStop`).
5. **Без чего не работает HPA?** Без **metrics-server** и
   без **`resources.requests.cpu`** в Deployment - utilization считается в
   процентах от requests; без них TARGETS будет `<unknown>`.

## Вывод

Kubernetes по умолчанию знает только, жив ли процесс, - всё остальное ему
нужно объяснить. Пробы объясняют, что значит "жив" (liveness), "готов
принимать трафик" (readiness) и "ещё стартует" (startup), и неправильная проба
опаснее отсутствующей: она сама убивает здоровые поды и устраивает флаппинг.
Requests - это бронь для планировщика и база для HPA и QoS, limits - потолок,
причём для памяти жёсткий (OOMKill), а для CPU мягкий (throttling).
Надёжное обновление и масштабирование складываются из всего этого вместе:
readiness + `maxUnavailable: 0` дают выкатку без простоя, requests + HPA -
масштабирование под нагрузку.

---

**Файлы:**
[deployment-v3.yaml](deployment-v3.yaml) ·
[deployment-liveness.yaml](deployment-liveness.yaml) ·
[deployment-readiness.yaml](deployment-readiness.yaml) ·
[service.yaml](service.yaml) ·
[deployment-startup.yaml](deployment-startup.yaml) ·
[deployment-resources.yaml](deployment-resources.yaml) ·
[qos/](qos/) ·
[hpa.yaml](hpa.yaml) ·
[broken-fixed/](broken-fixed/) ·
[final.yaml](final.yaml)
