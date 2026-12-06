# Отчёт по лабораторной работе № 2
## «Kubernetes. Конфигурация и доступ»

**Студент:** Мельникова Виктория Леонидовна
**Группа:** МИНДА251
**Дата:** 06.12.2026

Окружение: WSL2, minikube (docker-драйвер), Kubernetes `v1.37.0`.

---

## Задание 0. Проверка окружения

```
$ kubectl get nodes
NAME       STATUS   ROLES           AGE   VERSION
minikube   Ready    control-plane   53m   v1.37.0

$ docker build -t calc-app:v2 app/ && minikube image load calc-app:v2
$ minikube addons enable ingress
* The 'ingress' addon is enabled
$ kubectl create namespace demo
namespace/demo created

$ minikube image ls | grep calc-app
docker.io/library/calc-app:v2
docker.io/library/calc-app:v1
$ minikube addons list | grep -w ingress
│ ingress                     │ minikube │ enabled ✅ │ Kubernetes │
```

## Задание 1. Деплой без конфигурации

Манифест - [deployment-v2.yaml](deployment-v2.yaml) (2 реплики, `calc-app:v2`,
`imagePullPolicy: Never`, порт 5000; на этом шаге `envFrom` был закомментирован).

```
$ curl http://localhost:5000/config
{"app_name":"calc-app","calc_precision":2,"db_password":"<не задан>","db_user":"<не задан>"}
$ curl "http://localhost:5000/calc?op=div&a=10&b=3"
{"app":"calc-app","result":3.33}
```

- **Где заданы умолчания?** В ENV образа их нет (`docker run --rm calc-app:v2 env`
  показывает только `PATH`, `LANG`, `PYTHON_VERSION`…). Они записаны прямо в коде
  приложения, вторым аргументом `os.getenv`:
  ```
  $ grep -n "getenv" app/app.py
  15:APP_NAME = os.getenv("APP_NAME", "calc-app")
  16:CALC_PRECISION = int(os.getenv("CALC_PRECISION", "2"))
  37:        db_user=os.getenv("DB_USER", "<не задан>"),
  38:        db_password=os.getenv("DB_PASSWORD", "<не задан>"),
  ```
  Переменная не задана - берётся значение по умолчанию.

- **Почему зашитые значения - проблема для prod.** Чтобы поменять настройку,
  придётся править код, пересобирать образ и заново его выкатывать. Один и тот же
  образ нельзя запустить в dev/stage/prod с разными настройками, хотя должно быть
  наоборот: в каждое окружение уходит тот же образ, что прошёл тесты. Если же в образ
  зашит пароль, его увидит любой, у кого есть доступ к registry.

## Задание 2. ConfigMap

Манифест - [configmap.yaml](configmap.yaml) (`calc-config`, `APP_NAME: "calc-prod"`,
`CALC_PRECISION: "4"`; в задании 4 значение поменялось на `"1"`).

Эксперимент без кавычек (`CALC_PRECISION: 4`):
```
$ kubectl apply -f configmap.yaml --dry-run=client -o yaml
data:
  APP_NAME: calc-prod
  CALC_PRECISION: 4                 # клиентская проверка пропустила

$ kubectl apply -f configmap.yaml --dry-run=server
Error from server (BadRequest): error when creating "configmap.yaml": ConfigMap in
version "v1" cannot be handled as a ConfigMap: json: cannot unmarshal number into
Go struct field ConfigMap.data of type string
```
В этой версии kubectl клиентский `--dry-run=client` ошибку не показал, а API server
отклонил манифест. С кавычками всё создалось:
```
$ kubectl get configmap calc-config -n demo -o yaml
apiVersion: v1
data:
  APP_NAME: calc-prod
  CALC_PRECISION: "4"
kind: ConfigMap
metadata:
  name: calc-config
  namespace: demo
  ...
```

- **Почему значения - только строки?** В API поле `data` ConfigMap объявлено как
  `map[string]string`. YAML читает `4` без кавычек как число, `true` - как булево
  значение, и сервер такое не принимает (`cannot unmarshal number ... of type string`).
  Это правильно: ConfigMap в итоге становится переменными окружения или файлами, а там
  есть только текст.
- **Где хранится ConfigMap?** В **etcd**, хранилище control plane. Читают и пишут его
  только через kube-apiserver. Проверила напрямую:
  ```
  $ kubectl exec -n kube-system etcd-minikube -- etcdctl ... get /registry/configmaps/demo/calc-config --keys-only
  /registry/configmaps/demo/calc-config
  ```

## Задание 3. ConfigMap → env

В [deployment-v2.yaml](deployment-v2.yaml) раскомментирован `envFrom` →
`configMapRef: calc-config`.

```
$ curl http://localhost:5000/config
{"app_name":"calc-prod","calc_precision":4,"db_password":"<не задан>","db_user":"<не задан>"}
$ curl "http://localhost:5000/calc?op=div&a=10&b=3"
{"app":"calc-prod","result":3.3333}

$ kubectl get pods -n demo -o jsonpath='{range .items[*]}{.metadata.name}{"  "}{.spec.containers[0].image}{"\n"}{end}'
calc-app-cb5ccdd5f-b6grn  calc-app:v2
calc-app-cb5ccdd5f-h9tsq  calc-app:v2
```
Вывод: образ остался тем же `calc-app:v2`, поменялось только окружение контейнера.
Приложение стало вести себя по-другому без пересборки.

## Задание 4. Живая смена конфигурации (ловушка)

В ConfigMap поставила `CALC_PRECISION: "1"` и применила:
```
$ kubectl get cm calc-config -n demo -o jsonpath='{.data}'
{"APP_NAME":"calc-prod","CALC_PRECISION":"1"}

$ curl http://localhost:5000/config
{"app_name":"calc-prod","calc_precision":4,...}          # не изменилось

$ kubectl get pods -n demo
NAME                       READY   STATUS    RESTARTS   AGE
calc-app-cb5ccdd5f-b6grn   1/1     Running   0          36s
calc-app-cb5ccdd5f-h9tsq   1/1     Running   0          37s
$ kubectl exec deployment/calc-app -n demo -- printenv CALC_PRECISION
4
```

- **Шаг 2: почему не изменилось?** Переменные окружения записываются в процесс
  один раз, когда kubelet запускает контейнер, и потом не меняются. Поды не
  пересоздавались (возраст тот же, RESTARTS 0), поэтому внутри контейнера осталось
  `CALC_PRECISION=4`. Кроме того, приложение читает `os.getenv` только при импорте
  модуля, то есть при старте. Изменение ConfigMap поменяло объект в etcd, но уже
  работающие процессы об этом не узнали.

Починка:
```
$ kubectl rollout restart deployment/calc-app -n demo
NAME                       READY   STATUS        RESTARTS   AGE
calc-app-bd59fb7f5-c87zz   1/1     Running       0          0s
calc-app-bd59fb7f5-lzkzq   1/1     Running       0          1s
calc-app-cb5ccdd5f-b6grn   1/1     Terminating   0          40s
calc-app-cb5ccdd5f-h9tsq   1/1     Terminating   0          41s

$ curl http://localhost:5000/config
{"app_name":"calc-prod","calc_precision":1,...}
$ curl "http://localhost:5000/calc?op=div&a=10&b=3"
{"app":"calc-prod","result":3.3}
```

- **Шаг 4: как без простоя?** `rollout restart` не останавливает поды все разом.
  Он добавляет в шаблон пода аннотацию
  `kubectl.kubernetes.io/restartedAt: "2026-12-06T16:24:25+03:00"`, шаблон меняется,
  и Deployment делает обычный **rolling update** со стратегией
  `{"maxSurge":"25%","maxUnavailable":"25%"}`. Создаётся новый ReplicaSet, новые поды
  поднимаются, а старые гасятся по одному (это видно в выводе выше: новые уже Running,
  старые ещё Terminating). Чтобы простоя не было и в критичном приложении:
  - держать >= 2 реплик и задать `readinessProbe`: трафик на новый под пойдёт только
    после того, как он готов;
  - `maxUnavailable: 0`: старый под убирается только после того, как новый стал Ready;
  - PodDisruptionBudget;
  - заводить ConfigMap под новым именем (`calc-config-v2`) и менять ссылку в
    Deployment. Тогда смена конфигурации становится изменением шаблона, раскатывается
    постепенно и откатывается через `rollout undo` (так делают Kustomize
    `configMapGenerator` и Helm с checksum-аннотацией);
  - либо хранить конфигурацию в файле и научить приложение перечитывать его
    (задание 5).

## Задание 5. ConfigMap как файл

Манифесты - [configmap-file.yaml](configmap-file.yaml) (`calc-file-config`, ключ
`app.conf`) и [deployment-volume.yaml](deployment-volume.yaml) (том из ConfigMap
смонтирован в `/etc/calc`).

```
$ kubectl exec deployment/calc-app -n demo -- ls -la /etc/calc
drwxr-xr-x 2 root root 4096 Dec  6 13:24 ..2026_12_06_13_24_35.4088031783
lrwxrwxrwx 1 root root   32 Dec  6 13:24 ..data -> ..2026_12_06_13_24_35.4088031783
lrwxrwxrwx 1 root root   15 Dec  6 13:24 app.conf -> ..data/app.conf

$ kubectl exec deployment/calc-app -n demo -- cat /etc/calc/app.conf
# Конфигурация калькулятора
app_name = calc-file
precision = 4
mode = production
```

Горячее обновление: `mode = production` → `mode = debug`, `kubectl apply`, поды
не трогала.
```
$ kubectl apply -f configmap-file.yaml
configmap/calc-file-config configured
# опрашивала cat в цикле - файл сменился через 74 секунды
$ kubectl exec calc-app-8f4d8497b-2mqql -n demo -- cat /etc/calc/app.conf
# Конфигурация калькулятора
app_name = calc-file
precision = 4
mode = debug

$ kubectl exec calc-app-8f4d8497b-2mqql -n demo -- ls -la /etc/calc
drwxr-xr-x 2 root root 4096 Dec  6 13:25 ..2026_12_06_13_25_53.2937497813
lrwxrwxrwx 1 root root   32 Dec  6 13:25 ..data -> ..2026_12_06_13_25_53.2937497813
lrwxrwxrwx 1 root root   15 Dec  6 13:24 app.conf -> ..data/app.conf

$ kubectl get pods -n demo
NAME                       READY   STATUS    RESTARTS   AGE
calc-app-8f4d8497b-2mqql   1/1     Running   0          79s      # тот же под
```
Файл обновился, хотя под не пересоздавался. kubelet периодически сверяет том с
ConfigMap (период синхронизации плюс TTL кэша, обычно до минуты-двух). Новую версию
он кладёт в каталог с отметкой времени и атомарно перебрасывает на него симлинк
`..data`. Поэтому приложение никогда не увидит наполовину записанный файл.

| | env (`envFrom` / `env`) | файл (volume) |
|---|---|---|
| Обновление без restart | нет: значения записываются при старте контейнера | да: kubelet обновляет файл сам (здесь 74 с) |
| Нужно ли перечитывать | значения не изменятся, нужен restart пода | да: приложение должно заново прочитать файл (inotify/таймер/SIGHUP), иначе оно держит старые значения в памяти |
| Удобство для целого конфиг-файла | неудобно: каждая настройка — отдельная переменная | удобно: готовый `nginx.conf`, `app.conf`, JSON/YAML кладётся целиком |
| Подвох | — | при `subPath` файл **не** обновляется |

Само приложение calc-app:v2 читает только env и файл `/etc/calc/app.conf` не
использует. Поэтому `/config` в этом задании показывал умолчания, а обновился только
файл.

## Задание 6. Secret: создаём и вскрываем

```
$ kubectl create secret generic db-credentials \
    --from-literal=username=calc_user --from-literal=password=s3cret-pass -n demo
$ kubectl get secret db-credentials -n demo -o yaml
apiVersion: v1
data:
  password: czNjcmV0LXBhc3M=
  username: Y2FsY191c2Vy
kind: Secret
...
type: Opaque

$ kubectl get secret db-credentials -n demo -o jsonpath='{.data.password}' | base64 -d
s3cret-pass
```
Декодированный пароль: **`s3cret-pass`**.

Дополнительно: в etcd minikube секрет тоже лежит открытым текстом, потому что
шифрование at rest не включено:
```
$ kubectl exec -n kube-system etcd-minikube -- etcdctl ... get /registry/secrets/demo/db-credentials | strings
s3cret-pass
	calc_user
```

- **Если base64 не защищает, зачем Secret?** base64 - это кодирование, а не
  шифрование. Оно нужно, чтобы в YAML можно было хранить бинарные данные. Ценность Secret не в формате, а в том, что это **отдельный тип
  объекта**, и с ним кластер обращается иначе:
  - **RBAC.** Доступ к `secrets` выдаётся отдельно от `configmaps`. Команду из шага 2
    может выполнить только тот, у кого есть право `get secrets` в этом namespace. Я
    могу её выполнить, потому что у меня admin-kubeconfig minikube. У обычного
    сервис-аккаунта пода такого права нет:
    ```
    $ kubectl auth can-i get secrets -n demo --as=system:serviceaccount:demo:default
    no
    ```
  - `kubectl describe` не печатает значения (`password: 11 bytes`);
  - можно включить шифрование в etcd (EncryptionConfiguration/KMS), и оно действует
    именно для Secret;
  - kubelet отдаёт Secret только тем нодам, где запущены использующие его поды, и
    монтирует его в tmpfs, то есть в памяти, а не на диске;
  - есть внешние хранилища (Vault, External Secrets, Sealed Secrets).
- **Чем Secret лучше ConfigMap:** отдельные права доступа, шифрование at rest, его
  не показывают в describe и логах, он не пишется на диск ноды.
  **Чем НЕ лучше:** по умолчанию данные хранятся так же открыто (base64 и plain в
  etcd). Любой, у кого есть `get secrets`, `exec` в под или право создать под с этим
  секретом, прочитает значение.

## Задание 7. Secret в поде

Манифест - [deployment-secret.yaml](deployment-secret.yaml)
(`secretKeyRef`: `db-credentials/username` → `DB_USER`, `password` → `DB_PASSWORD`).

```
$ curl http://localhost:5000/config
{"app_name":"calc-app","calc_precision":2,"db_password":"s3cret-pass","db_user":"calc_user"}

$ kubectl exec deployment/calc-app -n demo -- env | grep DB_
DB_USER=calc_user
DB_PASSWORD=s3cret-pass
```
Внутри пода секрет виден открытым текстом всем, у кого есть `exec`.

- **Почему `APP_NAME` снова `calc-app`?** `kubectl apply` заменяет шаблон пода целиком
  тем, что написано в файле. В `deployment-secret.yaml` есть только `env` с двумя
  ключами секрета, а блока `envFrom: configMapRef: calc-config` нет. Новые поды
  запустились без переменных из ConfigMap, поэтому приложение взяло умолчания из кода
  (`calc-app`, precision 2).
- **Как вернуть обе конфигурации сразу:** в одном контейнере можно указать и
  `envFrom`, и `env`. Рабочий манифест - [deployment-full.yaml](deployment-full.yaml)
  (плюс том с `app.conf` из задания 5):
  ```
  $ kubectl apply -f deployment-full.yaml
  $ curl http://localhost:5000/config
  {"app_name":"calc-prod","calc_precision":1,"db_password":"s3cret-pass","db_user":"calc_user"}
  $ kubectl exec deployment/calc-app -n demo -- cat /etc/calc/app.conf
  ...
  mode = debug
  ```
  Если одна и та же переменная пришла и из `envFrom`, и из `env`, побеждает `env`.

## Задание 8. Гигиена секретов

```
$ kubectl get secret db-credentials -n demo -o yaml > my-secret.yaml
$ git status --short
?? my-secret.yaml
$ grep password my-secret.yaml | awk '{print $2}' | base64 -d
s3cret-pass
$ rm -f my-secret.yaml
```

- **Почему `my-secret.yaml` нельзя коммитить?** base64 декодируется одной командой
  без всякого ключа, так что в файле по сути лежит пароль открытым текстом. После
  коммита он остаётся в истории git навсегда: даже если файл потом удалить, его можно
  достать из старых коммитов, форков, клонов и CI-кэшей. Репозиторий видит
  гораздо больше людей и систем, чем есть доступа к `secrets` в кластере, то есть
  RBAC-защита из задания 6 обходится. Утёкший пароль остаётся только сменить.
  Вдобавок в выгрузке есть служебные поля (`uid`, `resourceVersion`,
  `creationTimestamp`), которым в манифестах не место.
  Как правильно: секреты не держать в git (`.gitignore`) или держать только
  зашифрованными (Sealed Secrets, SOPS), либо брать из Vault/External Secrets, а в
  CI - из защищённых переменных.

Шаг 2 — [secret.yaml](secret.yaml):
```
$ echo -n "newpassword" | base64
bmV3cGFzc3dvcmQ=
$ kubectl apply -f secret.yaml
secret/api-token created
$ kubectl get secret api-token -n demo -o jsonpath='{.data.password}' | base64 -d
newpassword
```
Ключ `-n` обязателен: `echo "newpassword" | base64` даёт `bmV3cGFzc3dvcmQK`.
Это закодированный перевод строки, и пароль получился бы `newpassword\n`.

> `secret.yaml` здесь учебный, а значение `newpassword` выдумано.

## Задание 9. Service ClusterIP

Манифест - [service-clusterip.yaml](service-clusterip.yaml) (`calc-service`,
`ClusterIP`, selector `app: calc-app`, `80 → 5000`).

```
$ kubectl get svc calc-service -n demo
NAME           TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
calc-service   ClusterIP   10.103.42.118   <none>        80/TCP    0s
```

Снаружи (с хоста WSL):
```
$ curl --max-time 5 http://localhost/calc
curl: (7) Failed to connect to localhost port 80 after 0 ms: Couldn't connect to server
$ curl --max-time 5 "http://10.103.42.118/calc?op=mul&a=6&b=7"
curl: (28) Operation timed out after 5059 milliseconds with 0 bytes received
```

Изнутри кластера:
```
$ kubectl run curl-test --rm -i --image=curlimages/curl -n demo \
    --restart=Never --quiet -- curl -s "http://calc-service/calc?op=mul&a=6&b=7"
{"app":"calc-prod","result":42.0}

# resolv.conf пода и резолв имени:
search demo.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
Address: 10.103.42.118
```

- **Почему с хоста нельзя, а из пода можно?** ClusterIP - это виртуальный адрес из
  внутренней подсети сервисов кластера (`10.96.0.0/12`). Он не привязан ни к одному
  сетевому интерфейсу, и маршрута к нему с хоста нет. Пакеты на него перехватывают
  правила kube-proxy (iptables), а эти правила работают только на нодах кластера.
  На `localhost:80` хоста никто не слушает вообще: Service не открывает портов на
  машине. Под же находится внутри сети кластера. Его DNS-запросы уходят в CoreDNS
  (`10.96.0.10`), и короткое имя `calc-service` через search-домен
  `demo.svc.cluster.local` превращается в `10.103.42.118`. Дальше kube-proxy на ноде
  отправляет трафик на `podIP:5000`. Так и задумано: ClusterIP - это внутренняя точка
  входа для общения сервисов между собой.

## Задание 10. Selector и endpoints

До поломки:
```
$ kubectl describe svc calc-service -n demo | grep -A3 Endpoints
Endpoints:                10.244.0.193:5000,10.244.0.194:5000
$ kubectl get endpointslices -n demo
NAME                 ADDRESSTYPE   PORTS   ENDPOINTS                   AGE
calc-service-9zvjx   IPv4          5000    10.244.0.193,10.244.0.194   18s
```

Поломка (`selector: app=net-takogo`):
```
$ kubectl describe svc calc-service -n demo
Selector:                 app=net-takogo
Endpoints:
$ kubectl get endpointslices -n demo
NAME                 ADDRESSTYPE   PORTS     ENDPOINTS   AGE
calc-service-9zvjx   IPv4          <unset>   <unset>     18s

$ kubectl run curl-test ... -- curl -sS --max-time 5 "http://calc-service/health"
curl: (7) Failed to connect to calc-service:80 after 1 ms: Could not connect to server

$ kubectl get pods -n demo
NAME                        READY   STATUS    RESTARTS   AGE
calc-app-59554b5d46-p65jz   1/1     Running   0          38s     # поды живы
calc-app-59554b5d46-p8jvk   1/1     Running   0          37s
```
DNS отработал (имя резолвится в ClusterIP), но соединение отвергнуто сразу, потому
что за адресом нет ни одного backend'а.

Починка:
```
$ kubectl patch svc calc-service -n demo -p '{"spec":{"selector":{"app":"calc-app"}}}'
Selector:                 app=calc-app
Endpoints:                10.244.0.193:5000,10.244.0.194:5000
$ kubectl run curl-test ... -- curl -s "http://calc-service/health"
{"status":"ok"}
```

- **Что связывает Service с подами?** Только **labels и selector**. Имена
  Deployment/подов, "кто кого создал" для этой связи не важны. Контроллер
  EndpointSlice постоянно ищет поды, у которых labels совпадают с `spec.selector`
  сервиса и которые находятся в состоянии Ready, и записывает их IP:targetPort в
  Endpoints. По этому списку kube-proxy и балансирует трафик. Если selector ни с чем
  не совпадает, список пуст, и сервис "пустой", хотя поды живы. Диагностика:
  `kubectl describe svc` (Endpoints пустой), сравнить
  `kubectl get svc -o wide` (SELECTOR) с `kubectl get pods --show-labels`.

## Задание 11. NodePort

```
$ kubectl patch svc calc-service -n demo -p '{"spec":{"type":"NodePort"}}'
$ kubectl get svc calc-service -n demo
NAME           TYPE       CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
calc-service   NodePort   10.103.42.118   <none>        80:31310/TCP   32s

$ minikube service calc-service -n demo --url
http://127.0.0.1:44489
! Because you are using a Docker driver on linux, the terminal needs to be open to run it.

$ curl "http://127.0.0.1:44489/calc?op=mul&a=6&b=7"
{"app":"calc-prod","result":42.0}
```
В WSL с docker-драйвером IP ноды `192.168.49.2` с хоста недоступен
(`curl http://192.168.49.2:31310/health` → таймаут). Поэтому `minikube service`
поднимает туннель на `127.0.0.1`, как на macOS. С самой ноды порт отвечает:
`minikube ssh -- curl -s http://localhost:31310/health` → `{"status":"ok"}`.

- **В чём проблема при 200 приложениях?**
  - Портов всего ~2768 (30000–32767), это общий ресурс на весь кластер, и за ними
    надо следить, чтобы не было конфликтов.
  - Каждый сервис открыт на **всех** нодах, и каждый порт нужно отдельно разрешать
    в firewall и отдельно мониторить.
  - Клиенты ходят на `IP:31310`: нет имён, нет стандартного порта 80/443, а HTTPS
    пришлось бы настраивать в каждом приложении отдельно.
  - Нет маршрутизации по хосту и пути, и нет единой точки для TLS, логов и лимитов.

  Эту проблему решает **Ingress**: одна точка входа (контроллер), а за ней
  маршрутизация по имени хоста или пути на сколько угодно ClusterIP-сервисов.

## Задание 12. Сравнение типов Service

Для полноты переключала тип и на LoadBalancer:
```
NAME           TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)
calc-service   LoadBalancer   10.103.42.118   <pending>     80:31310/TCP
```
В minikube нет облачного балансировщика, поэтому `EXTERNAL-IP` висит в `<pending>`,
пока не запустишь `minikube tunnel`. Видно, что LoadBalancer сам включает в себя
NodePort (`80:31310`), а NodePort - ClusterIP.

| | ClusterIP | NodePort | LoadBalancer |
|---|---|---|---|
| Где доступен | только внутри кластера (поды, ноды) | снаружи: `IP_любой_ноды:30000–32767` (+ всё, что умеет ClusterIP) | снаружи: отдельный внешний IP/DNS облачного балансировщика на 80/443 (+ NodePort + ClusterIP) |
| Команда/способ доступа | DNS-имя `calc-service.demo` из пода; `kubectl port-forward svc/...` для отладки | `http://<nodeIP>:31310`; в minikube — `minikube service calc-service --url` | `http://<EXTERNAL-IP>`; в minikube — `minikube tunnel` |
| Типичный сценарий | внутренние сервисы: БД, кэш, backend API, а также сервисы за Ingress | отладка, демо, bare-metal без балансировщика, сам ingress-контроллер в minikube | публикация в облаке (EKS/GKE/AKS); обычно один LB на ingress-контроллер, а не на каждое приложение |

Выбор:
- **(а) PostgreSQL для внутреннего приложения - ClusterIP:** к базе ходит только
  приложение внутри кластера, а выставлять её наружу значит открыть лишнюю поверхность
  атаки.
- **(б) Публичный сайт в облаке - LoadBalancer** (на практике один LoadBalancer у
  ingress-контроллера, а сайт за ним как ClusterIP + Ingress): облако выдаёт
  стабильный внешний IP на 80/443 с отказоустойчивостью и health-check'ами.
- **(в) Отладочный стенд для заказчика из аудитории — NodePort:** быстро и без
  облака, достаточно открыть `IP_ноды:порт` в локальной сети, а после демо стенд
  сносится.

Вернула ClusterIP:
```
$ kubectl patch svc calc-service -n demo -p '{"spec":{"type":"ClusterIP"}}'
NAME           TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE   SELECTOR
calc-service   ClusterIP   10.103.42.118   <none>        80/TCP    47s   app=calc-app
```
ClusterIP при смене типа не изменился: тот же объект, к нему просто добавлялись
внешние "слои".

## Задание 13. Ingress: контроллер

```
$ kubectl get pods -n ingress-nginx
NAME                                       READY   STATUS      RESTARTS        AGE
ingress-nginx-admission-create-hpc5v       0/1     Completed   0               4m48s
ingress-nginx-admission-patch-cf4zv        0/1     Completed   2 (4m34s ago)   4m48s
ingress-nginx-controller-d7cd8c989-s2fft   1/1     Running     0               4m48s

$ kubectl get svc -n ingress-nginx
NAME                                 TYPE        CLUSTER-IP       EXTERNAL-IP   PORT(S)                      AGE
ingress-nginx-controller             NodePort    10.111.215.117   <none>        80:32427/TCP,443:30667/TCP   4m48s
ingress-nginx-controller-admission   ClusterIP   10.100.229.152   <none>        443/TCP                      4m48s

$ kubectl get ingressclass
NAME              CONTROLLER             PARAMETERS   AGE
nginx (default)   k8s.io/ingress-nginx   <none>       4m49s
```
- **Тип Service контроллера - `NodePort`** (80:32427, 443:30667). Кроме того, у
  контейнера контроллера в minikube прописаны `hostPort: 80` и `hostPort: 443`, так
  что он слушает 80/443 прямо на IP ноды. В облаке на его месте был бы LoadBalancer.

Запрос без правил:
```
$ curl --max-time 5 http://$(minikube ip)/       # с хоста WSL адрес недоступен (docker-драйвер)
$ minikube ssh -- curl -s http://localhost/
<html>
<head><title>404 Not Found</title></head>
<body>
```
Контроллер отвечает 404: nginx работает, но ни одного правила под этот запрос нет.

- **Почему все правила живут в одном месте?** Снаружи открыт только **один**
  сервис - ingress-контроллер (обычный nginx-reverse-proxy в поде). Сам по себе
  Ingress - это просто набор правил "host/path → Service:port", хранящийся в API.
  Контроллер следит за всеми Ingress-объектами кластера (класс `nginx`) и собирает из
  них один `nginx.conf`. Поэтому прикладным сервисам NodePort/LoadBalancer не нужен:
  они остаются ClusterIP, а TLS, маршрутизация, логи и лимиты настраиваются в одной
  точке входа.

## Задание 14. Ingress: правило calc.local

Манифест — [ingress.yaml](ingress.yaml) (`calc-ingress`, host `calc.local` →
`calc-service:80`).

```
$ kubectl get ingress -n demo
NAME           CLASS   HOSTS        ADDRESS        PORTS   AGE
calc-ingress   nginx   calc.local   192.168.49.2   80      65s

$ kubectl describe ingress calc-ingress -n demo
Rules:
  Host        Path  Backends
  ----        ----  --------
  calc.local
              /   calc-service:80 (10.244.0.193:5000,10.244.0.194:5000)
```

**вариант Б** - port-forward на контроллер. Чтобы
имя `calc.local` резолвилось как через `/etc/hosts`, использовался `curl --resolve`:
```
$ kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 18080:80 &

$ curl -H "Host: calc.local" http://localhost:18080/health
{"status":"ok"}
$ curl --resolve calc.local:18080:127.0.0.1 http://calc.local:18080/health
{"status":"ok"}
$ curl --resolve calc.local:18080:127.0.0.1 "http://calc.local:18080/calc?op=mul&a=6&b=7"
{"app":"calc-prod","result":42.0}

$ curl -o /dev/null -w "%{http_code}\n" http://localhost:18080/health      # без Host
404
```
С самой ноды, через настоящий IP ingress (как было бы с `/etc/hosts`):
```
$ minikube ssh -- "curl -s -H 'Host: calc.local' 'http://192.168.49.2/calc?op=mul&a=6&b=7'"
{"app":"calc-prod","result":42.0}
```

**Путь запроса (5 элементов):**
```
браузер/curl ──(DNS: /etc/hosts calc.local → IP)──►
   Ingress-контроллер (nginx, Service NodePort/hostPort :80)
     └─ правило Ingress calc-ingress: Host calc.local, path / ─►
   Service calc-service (ClusterIP 10.103.42.118:80)
     └─ selector app=calc-app → Endpoints ─►
   Pod calc-app (10.244.0.19x:5000) → контейнер Flask
```
Пять элементов: **Браузер → Ingress-контроллер → Ingress (правило) → Service →
Pod**. Контроллер на деле берёт адреса подов из EndpointSlice сервиса и проксирует
прямо на `podIP:5000`, без kube-proxy. Логически запрос всё равно проходит через
Service.

## Задание 15. Два приложения через один Ingress

Манифесты:
- [web.yaml](web.yaml): Deployment `web` (nginx:1.27, 1 реплика, порт 80) и Service
  `web-service`. Тип **ClusterIP**: наружу nginx публикует Ingress, NodePort ему не
  нужен.
- [ingress-multi.yaml](ingress-multi.yaml): тот же `calc-ingress`, в который дописано
  второе правило `web.local → web-service:80`.

```
$ kubectl get deploy,svc,ingress -n demo
NAME                       READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/calc-app   2/2     2            2           5m59s
deployment.apps/web        1/1     1            1           19s

NAME                   TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
service/calc-service   ClusterIP   10.103.42.118   <none>        80/TCP    2m44s
service/web-service    ClusterIP   10.111.98.108   <none>        80/TCP    19s

NAME                                     CLASS   HOSTS                  ADDRESS        PORTS   AGE
ingress.networking.k8s.io/calc-ingress   nginx   calc.local,web.local   192.168.49.2   80      102s

Rules:
  Host        Path  Backends
  calc.local  /   calc-service:80 (10.244.0.193:5000,10.244.0.194:5000)
  web.local   /   web-service:80 (10.244.0.199:80)
```
`/etc/hosts` по аналогии: `echo "$(minikube ip) web.local" | sudo tee -a /etc/hosts`.
Здесь, как и в задании 14, имя через `--resolve`.

```
$ curl --resolve web.local:18080:127.0.0.1 http://web.local:18080/ | grep -i "<title>\|<h1>"
<title>Welcome to nginx!</title>
<h1>Welcome to nginx!</h1>
$ curl --resolve calc.local:18080:127.0.0.1 "http://calc.local:18080/calc?op=mul&a=6&b=7"
{"app":"calc-prod","result":42.0}
```
Первый запрос к `web.local` сразу после apply вернул 404: контроллеру нужно пару
секунд, чтобы перезагрузить nginx (`"Backend successfully reloaded"` в логах). В логе
контроллера видно, куда ушёл запрос:
`"GET / HTTP/1.1" 200 615 ... [demo-web-service-80] [] 10.244.0.199:80`.

- **Можно ли одним Ingress обслужить оба хоста? А нужно ли?** Можно: `rules` - это
  список, и в одном объекте может быть сколько угодно хостов и путей. Но держать всё
  в одном объекте нужно не всегда. Для двух связанных сервисов одной команды это
  удобно. Для независимых приложений лучше **по Ingress на приложение**: у каждого
  свой владелец, свой жизненный цикл и namespace, свои аннотации (TLS, rewrite,
  лимиты), и правка или удаление одного приложения не задевает другое. Сервис из
  другого namespace одно правило вообще не может адресовать. Контроллер всё равно
  сливает все Ingress в один конфиг, так что разделение на объекты ничего не стоит.

## Задание 16. Инцидент: сломанная цепочка доступа

```
$ kubectl apply -f templates/broken/
ingress.networking.k8s.io/calc-ingress configured
service/calc-service configured
deployment.apps/calc-app configured
$ curl -o /dev/null -w "%{http_code}" --resolve calc.local:18080:127.0.0.1 http://calc.local:18080/health
503
```

Диагностика сверху вниз:

**1. Ingress.** ADDRESS есть, но backend указывает на несуществующий сервис:
```
$ kubectl describe ingress calc-ingress -n demo
  calc.local  /   calc-svc:80 (<error: services "calc-svc" not found>)
$ kubectl get svc -n demo
calc-service   ClusterIP   10.103.42.118   ...
web-service    ClusterIP   10.111.98.108   ...
```
После починки по-прежнему 503: следующий уровень пустой.
```
  calc.local  /   calc-service:80 ()          # сервис найден, но backend'ов нет
```

**2. Service.** Selector не совпадает с labels подов:
```
$ kubectl describe svc calc-service -n demo | grep -E "Selector|Endpoints"
Selector:                 app=calc-ap
Endpoints:
$ kubectl get pods -n demo --show-labels
calc-app-59554b5d46-p65jz   1/1     Running             ...   app=calc-app,...
calc-app-d96d56689-rfggc    0/1     ErrImageNeverPull   ...   app=calc-app,...
```
После починки появился endpoint `10.244.0.193:5000`, и через несколько секунд
calc.local ответил **200**, хотя третья поломка ещё на месте.

**3. Deployment.** Новый ReplicaSet не может запустить под:
```
$ kubectl get rs -n demo -o wide
calc-app-59554b5d46   1   1   1   ...   calc-app:v2      # старая ревизия ещё жива
calc-app-d96d56689    1   1   0   ...   calc-app:v3
$ kubectl describe pod calc-app-d96d56689-rfggc -n demo
  Warning  ErrImageNeverPull  kubelet  Container image "calc-app:v3" is not present with pull policy of Never
$ kubectl rollout status deployment/calc-app -n demo
Waiting for deployment "calc-app" rollout to finish: 1 old replicas are pending termination...
```
Почему сервис при этом отвечал: rolling update не убил старый под, пока новый не
стал Ready, поэтому трафик обслуживала старая ревизия `v2`. Поломка была
**замаскирована**: rollout завис, но пользователи этого не видели. При первом
деплое в пустой namespace или после рестарта старого пода был бы полный отказ.

После всех трёх исправлений:
```
$ kubectl apply -f broken-fixed/03-deployment.yaml
deployment "calc-app" successfully rolled out
Endpoints:                10.244.0.201:5000
$ curl --resolve calc.local:18080:127.0.0.1 http://calc.local:18080/health
{"status":"ok"}
$ curl --resolve calc.local:18080:127.0.0.1 "http://calc.local:18080/calc?op=mul&a=6&b=7"
{"app":"calc-app","result":42.0}
```
Исправленные манифесты - [broken-fixed/](broken-fixed/).

| # | Поломка | Как нашли (команда) | Как починили |
|---|---|---|---|
| 1 | Ingress → backend `calc-svc` (такого Service нет) | `kubectl describe ingress calc-ingress -n demo` → `<error: services "calc-svc" not found>`; `kubectl get svc -n demo` | `service.name: calc-service` ([01-ingress.yaml](broken-fixed/01-ingress.yaml)) |
| 2 | Service selector `app: calc-ap` (опечатка) → пустые Endpoints, 503 | `kubectl describe svc calc-service -n demo` → `Endpoints:` пусто; сравнить с `kubectl get pods --show-labels` | `selector: app: calc-app` ([02-service.yaml](broken-fixed/02-service.yaml)) |
| 3 | Deployment с образом `calc-app:v3`, которого нет в minikube (`imagePullPolicy: Never`) → под `ErrImageNeverPull`, rollout завис | `kubectl get pods` / `kubectl get rs -o wide`; `kubectl describe pod` → Events `ErrImageNeverPull`; `kubectl rollout status` висит | `image: calc-app:v2` ([03-deployment.yaml](broken-fixed/03-deployment.yaml)); альтернатива — собрать и загрузить v3 или `kubectl rollout undo` |

После инцидента была вернута полная конфигурацию: `kubectl apply -f deployment-full.yaml
-f ingress-multi.yaml`. В сломанном `03-deployment.yaml` нет envFrom/env, поэтому
после починки `/config` показывал `calc-app`.

## Задание 17. Разбор и закрепление

1. **Почему конфигурацию нельзя зашивать в образ?** Образ должен быть одним и тем же
   артефактом для всех окружений: что протестировали, то и выкатываем. Если настройки
   зашиты в образ, на каждое окружение и каждое изменение нужна пересборка, нельзя
   поменять параметр без релиза, а пароли в образе видит любой, у кого есть доступ к
   registry.
2. **ConfigMap vs Secret.** Технически почти одно и то же: объект API в etcd с
   `data: map[string]string`, подключается через env, envFrom или volume. Отличия у
   Secret: значения в base64 (можно хранить бинарные данные), отдельные RBAC-права,
   поддерживается шифрование в etcd, монтируется в tmpfs, `describe` не печатает
   значения. По назначению ConfigMap - для несекретных настроек (имена, флаги,
   конфиг-файлы), а Secret - для паролей, токенов, ключей и сертификатов.
3. **base64 — защита? Что реально защищает Secret?** Нет, это кодирование:
   `base64 -d` без ключа (задание 6). Защищают **RBAC** (кто может `get secrets`,
   `exec` и создавать поды в namespace), **шифрование etcd at rest**
   (EncryptionConfiguration/KMS), то, что секрет не хранится в git (Sealed Secrets,
   SOPS, Vault, External Secrets), и минимальные права сервис-аккаунтов. В minikube
   без шифрования секрет лежит в etcd открытым текстом (проверено).
4. **Почему env требует restart, а файл — нет?** Окружение процесса задаётся один раз
   при запуске контейнера (`execve`) и снаружи не меняется, поэтому нужен новый
   контейнер (`rollout restart`). Volume из ConfigMap —-это каталог на ноде, который
   kubelet периодически синхронизирует с API и атомарно подменяет через симлинк
   `..data`, так что файл в работающем поде меняется сам. Приложение при этом должно перечитать файл. 
5. **Что связывает Service и Pod? Как диагностировать «пустой» сервис?** Связывают
   labels пода и `spec.selector` сервиса. По ним контроллер собирает Endpoints, куда
   попадают только Ready-поды. Диагностика:
   `kubectl describe svc <svc>` (Endpoints пустые?) →
   `kubectl get svc <svc> -o wide` (SELECTOR) vs `kubectl get pods --show-labels`
   (совпадают ли labels, нет ли опечатки) → `kubectl get pods` (поды READY? если не
   Ready, они в Endpoints не попадут) → `targetPort` совпадает с портом, который
   слушает контейнер? → проверка изнутри `kubectl run curl-test ... curl http://svc`.
6. **Тип Service для БД? Для публичного сайта?** Для БД - **ClusterIP**: нужна
   только приложениям внутри кластера, и наружу её открывать небезопасно. Для
   публичного сайта - **ClusterIP + Ingress**, а ingress-контроллер выставлен через
   **LoadBalancer** (в облаке) или NodePort/hostPort (bare-metal, minikube). Один
   внешний адрес на 80/443, TLS и маршрутизация по именам в одной точке. Отдельный
   LoadBalancer на каждый сайт дорог, NodePort неудобен (нестандартные порты, нет
   имён).
7. **Полный путь запроса через Ingress:**
   `http://calc.local/calc` → DNS (`/etc/hosts`: calc.local → 192.168.49.2) → нода,
   порт 80 (hostPort или NodePort Service `ingress-nginx-controller`) → **под
   ingress-контроллера nginx** → поиск правила в **Ingress** `calc-ingress` по
   заголовку `Host: calc.local` и пути `/` → backend **Service** `calc-service:80` →
   контроллер берёт из его EndpointSlice адрес Ready-пода → **Pod** `calc-app`
   `10.244.0.x:5000` → Flask → ответ тем же путём обратно.

### Финальный челлендж

```
$ kubectl apply -f final.yaml
namespace/final created
configmap/calc-config created
deployment.apps/calc-app created
service/calc-service created
ingress.networking.k8s.io/calc-ingress created
deployment "calc-app" successfully rolled out

$ curl --resolve final.local:18080:127.0.0.1 http://final.local:18080/config
{"app_name":"calc-final","calc_precision":2,"db_password":"<не задан>","db_user":"<не задан>"}
от apply до ответа: 8 с

$ kubectl get ingress -A
NAMESPACE   NAME           CLASS   HOSTS                  ADDRESS        PORTS   AGE
demo        calc-ingress   nginx   calc.local,web.local   192.168.49.2   80      3m15s
final       calc-ingress   nginx   final.local            192.168.49.2   80      8s
```
Одинаковые имена `calc-config`, `calc-app`, `calc-service`, `calc-ingress` в `demo`
и `final` не конфликтуют, потому что namespace изолирует имена. А вот хосты в
Ingress у одного контроллера должны быть уникальны на весь кластер.

## Вывод

Конфигурация отделена от образа. Один и тот же `calc-app:v2` в разных средах
становится `calc-prod`, `calc-final` или получает пароль БД, а меняются только
ConfigMap и Secret. Env проще всего, но требует перезапуска, а файл из ConfigMap
обновляется на лету. Secret - это механизм разграничения доступа, а не шифрование.
С доступом то же разделение по слоям: Pod ← Service по labels (ClusterIP для
внутреннего трафика) ← Ingress по имени хоста (одна внешняя точка входа). Поэтому
поломку на любом уровне можно найти, проходя цепочку сверху вниз.

---

**Файлы:**
[deployment-v2.yaml](deployment-v2.yaml) ·
[configmap.yaml](configmap.yaml) ·
[configmap-file.yaml](configmap-file.yaml) ·
[deployment-volume.yaml](deployment-volume.yaml) ·
[deployment-secret.yaml](deployment-secret.yaml) ·
[deployment-full.yaml](deployment-full.yaml) ·
[secret.yaml](secret.yaml) ·
[service-clusterip.yaml](service-clusterip.yaml) ·
[ingress.yaml](ingress.yaml) ·
[web.yaml](web.yaml) ·
[ingress-multi.yaml](ingress-multi.yaml) ·
[broken-fixed/](broken-fixed/) ·
[final.yaml](final.yaml)
