# Отчёт по лабораторной работе № 1
## «Развёртывание приложения в Kubernetes»

**Студент:** Мельникова Виктория Леонидовна
**Группа:** МИНДА251
**Дата:** 06.12.2026

---

## Задание 1. Кластер

- Вывод `kubectl get nodes` (скриншот или текст):
![alt text](image.png)

```
$ kubectl get nodes -o wide
NAME       STATUS   ROLES           AGE   VERSION   INTERNAL-IP    EXTERNAL-IP   OS-IMAGE                         KERNEL-VERSION                             CONTAINER-RUNTIME
minikube   Ready    control-plane   17m   v1.37.0   192.168.49.2   <none>        Debian GNU/Linux 12 (bookworm)   6.6.87.2-microsoft-standard-WSL2 (amd64)   containerd://2.3.4
```

Из `kubectl describe node minikube`:
- Kubernetes (kubelet) — `v1.37.0`, container runtime — `containerd://2.3.4`
- Capacity: `cpu: 12`, `memory: 15918288Ki` (~15,2 ГиБ), `pods: 110`
- Conditions: `MemoryPressure=False`, `DiskPressure=False`, `PIDPressure=False`,
  `Ready=True`

Системные поды (`kubectl get pods -A`):
```
NAMESPACE     NAME                               READY   STATUS    RESTARTS   AGE
kube-system   coredns-559f6c778d-q847w           1/1     Running   0          16m
kube-system   etcd-minikube                      1/1     Running   0          16m
kube-system   kindnet-tcj4r                      1/1     Running   0          16m
kube-system   kube-apiserver-minikube            1/1     Running   0          16m
kube-system   kube-controller-manager-minikube   1/1     Running   0          16m
kube-system   kube-proxy-fj8tg                   1/1     Running   0          16m
kube-system   kube-scheduler-minikube            1/1     Running   0          16m
kube-system   storage-provisioner                1/1     Running   0          16m
```

- Сколько нод в кластере и почему?
В кластере одна нода (minikube). Команда `minikube start` по умолчанию
создаёт однонодовый кластер: control plane и рабочая нагрузка живут на одной
ноде (роль `control-plane`)

## Задание 2. Pod

- Команда, которой вы запустили под:
```
docker build -t calc-app:v1 app/
minikube image load calc-app:v1
kubectl run calc-pod --image=calc-app:v1 --image-pull-policy=Never --port=5000
```
```
$ kubectl get pods -o wide
NAME       READY   STATUS    RESTARTS   AGE   IP           NODE       NOMINATED NODE   READINESS GATES
calc-pod   1/1     Running   0          10s   10.244.0.3   minikube   <none>           <none>
```

- Ответ приложения на `/calc?op=mul&a=6&b=7`:
```
$ kubectl port-forward calc-pod 5000:5000 &
$ curl "http://localhost:5000/calc?op=mul&a=6&b=7"
{"result":42.0}
$ curl http://localhost:5000/health
{"status":"ok"}
```

- Что произошло после `kubectl delete pod`? Почему?
```
$ kubectl delete pod calc-pod
$ kubectl get pods
No resources found in default namespace.
```
Под удалился и не восстановился. Это "голый под", созданный напрямую:
над ним нет контроллера (ReplicaSet/Deployment), который хранил бы желаемое
количество копий и пересоздавал их. Удалив под, мы удалили и сам объект -
желаемого состояния должен быть под в кластере больше нет.

## Задание 3. Deployment

Манифест — [deployment.yaml](deployment.yaml) (namespace `demo`, 3 реплики,
`app: calc-app`, `calc-app:v1`, `imagePullPolicy: Never`, порт 5000).

- Вывод `kubectl get deployments,replicasets,pods -n demo`:
```
NAME                       READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/calc-app   3/3     3            3           1s

NAME                                  DESIRED   CURRENT   READY   AGE
replicaset.apps/calc-app-6f4d77fd67   3         3         3       1s

NAME                            READY   STATUS    RESTARTS   AGE
pod/calc-app-6f4d77fd67-j7bg6   1/1     Running   0          1s
pod/calc-app-6f4d77fd67-nt49j   1/1     Running   0          1s
pod/calc-app-6f4d77fd67-wpndh   1/1     Running   0          1s
```

- Объясните имена подов: из каких частей они состоят?
`calc-app-6f4d77fd67-j7bg6` = `<имя Deployment>-<хэш шаблона пода (ReplicaSet)>-<случайный суффикс пода>`.
- `calc-app` — Deployment;
- `calc-app-6f4d77fd67` — ReplicaSet, который создал Deployment; хэш
  (`pod-template-hash`) считается от шаблона пода, поэтому у каждой версии
  шаблона свой ReplicaSet;
- `j7bg6` — уникальный суффикс конкретного пода внутри ReplicaSet.

Цепочка управления: Deployment управляет ReplicaSet'ами (версиями),
ReplicaSet поддерживает нужное число подов.

- Что показал `kubectl rollout history`?
После `kubectl set image ... calc-app=calc-app:v2`:
```
$ kubectl rollout history deployment/calc-app -n demo
REVISION  CHANGE-CAUSE
1         <none>
2         <none>
```
Две ревизии: №1 — `calc-app:v1`, №2 — `calc-app:v2`. Каждой ревизии соответствует
свой ReplicaSet:
```
NAME                  DESIRED   CURRENT   READY   CONTAINERS   IMAGES
calc-app-58b78d4568   0         0         0       calc-app     calc-app:v2
calc-app-6f4d77fd67   3         3         3       calc-app     calc-app:v1
```
После `kubectl rollout undo` история стала `2, 3`: откат не возвращает
ревизию 1, а создаёт новую ревизию 3 с шаблоном v1 (ревизия 1 из списка
исчезает, т.к. это тот же шаблон). Старый ReplicaSet `6f4d77fd67` снова
масштабирован до 3, а ReplicaSet v2 - до 0 и оставлен для возможного отката.

Зачем нужен промежуточный ReplicaSet: он отвечает за одну версию шаблона и
поддерживает число её подов. Deployment над ним управляет *сменой версий* -
при rolling update плавно увеличивает новый ReplicaSet и уменьшает старый,
а старые ReplicaSet'ы хранит как историю для отката.

## Задание 4. Service

Манифест — [service.yaml](service.yaml) (`NodePort`, selector `app: calc-app`,
`port: 5000`, `targetPort: 5000`, `nodePort: 30500`).

```
$ kubectl get services -n demo
NAME       TYPE       CLUSTER-IP       EXTERNAL-IP   PORT(S)          AGE
calc-app   NodePort   10.110.167.118   <none>        5000:30500/TCP   3s
```

```
$ kubectl get pods -n demo -o wide
NAME                        READY   STATUS    RESTARTS   AGE   IP            NODE
calc-app-6f4d77fd67-7kbvw   1/1     Running   0          54s   10.244.0.12   minikube
calc-app-6f4d77fd67-j4mfr   1/1     Running   0          55s   10.244.0.11   minikube
calc-app-6f4d77fd67-xdftf   1/1     Running   0          56s   10.244.0.10   minikube

$ kubectl describe service calc-app -n demo | grep Endpoints
Endpoints:                10.244.0.11:5000,10.244.0.10:5000,10.244.0.12:5000
```
Три адреса — ровно IP трёх подов Deployment'а.

Проверка изнутри кластера по DNS-имени:
```
$ kubectl run curl-test --image=curlimages/curl --rm -it --restart=Never -- sh
/ $ curl "http://calc-app.demo:5000/calc?op=add&a=2&b=3"
{"result":5.0}
```
Снаружи (NodePort через туннель minikube, docker-драйвер в WSL):
```
$ minikube service calc-app -n demo --url
http://127.0.0.1:45389
$ curl "http://127.0.0.1:45389/calc?op=mul&a=6&b=7"
{"result":42.0}
```
Через `kubectl port-forward svc/calc-app -n demo 5000:5000` — `{"status":"ok"}`.

Балансировка (`kubectl logs -n demo -l app=calc-app --tail=3 --prefix=true`)
- запросы распределились по всем трём подам:
```
[pod/calc-app-6f4d77fd67-7kbvw/calc-app] 10.244.0.20 - - [06/Dec/2026 12:47:20] "GET /health HTTP/1.1" 200 -
[pod/calc-app-6f4d77fd67-j4mfr/calc-app] 10.244.0.19 - - [06/Dec/2026 12:47:21] "GET /health HTTP/1.1" 200 -
[pod/calc-app-6f4d77fd67-xdftf/calc-app] 10.244.0.16 - - [06/Dec/2026 12:47:17] "GET /health HTTP/1.1" 200 -
```

- Чем вы объясняете, что DNS-имя `calc-app.demo` работает изнутри кластера?
В кластере работает CoreDNS (под `coredns-...` в `kube-system`), который
автоматически создаёт для каждого Service запись
`<сервис>.<namespace>.svc.cluster.local` → ClusterIP сервиса. Каждый под
получает в `/etc/resolv.conf` адрес CoreDNS и search-домены
(`<ns>.svc.cluster.local`, `svc.cluster.local`, `cluster.local`), поэтому
короткое имя `calc-app.demo` дополняется до полного и резолвится в
ClusterIP `10.110.167.118`, а kube-proxy перенаправляет трафик на один из подов.

Как Service узнаёт, какие поды живы: по `selector` (`app=calc-app`)
контроллер EndpointSlice постоянно ищет поды с этой меткой, находящиеся в
состоянии Ready, и записывает их IP в Endpoints. Под умер/стал не Ready -
его адрес убирается из Endpoints; появился новый - добавляется.

## Задание 5. Scaling

- Что показал `kubectl describe service` после scale до 5 реплик?
```
$ kubectl scale deployment calc-app --replicas=5 -n demo
$ kubectl get deployment calc-app -n demo
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
calc-app   5/5     5            5           82s

$ kubectl describe service calc-app -n demo | grep Endpoints
Endpoints:                10.244.0.11:5000,10.244.0.10:5000,10.244.0.12:5000 + 2 more...
```
5 адресов: к трём прежним добавились `10.244.0.26` и `10.244.0.27`
(новые поды `calc-app-6f4d77fd67-p9jjq` и `-kk8wf`). Сервис не трогали -
новые поды несут метку `app: calc-app` и попали в Endpoints автоматически.

При `--replicas=2` три пода ушли в `Terminating`; затем `kubectl apply -f
deployment.yaml` (с `replicas: 3`) вернул `3/3`.

- В чём разница между `kubectl scale` и правкой YAML + apply?
  Какой способ выбрали бы для production?
`kubectl scale` - императивная команда: меняет `spec.replicas` прямо в
кластере, но манифест в репозитории об этом не знает. При следующем
`kubectl apply -f deployment.yaml` число реплик снова станет таким, как в
файле, - что и увидели (2 → 3). Правка YAML + `apply` - декларативный
способ: желаемое состояние описано в файле, который лежит в git, проходит
ревью, имеет историю и воспроизводим. Для production - декларативный
(YAML в git + apply/GitOps); `kubectl scale` годится для быстрых экспериментов
или аварийной ситуации с последующим переносом изменения в манифест.

- Эксперимент: что происходит с подами, которым не хватило ресурсов?
При `--replicas=50` на этой машине **все 50 подов стали Running** - Pending
не появилось. Причина: в базовом манифесте нет `resources.requests`, поэтому
scheduler считает, что поду ничего не нужно, а у ноды 12 CPU и лимит 110 подов.
Чтобы увидеть нехватку, масштабировала до 200 реплик (уже с
`requests: cpu 100m`):
```
$ kubectl get deployment calc-app -n demo
NAME       READY    UP-TO-DATE   AVAILABLE
calc-app   99/200   200          99
$ kubectl get pods -n demo ... | sort | uniq -c
    101 Pending
     99 Running

$ kubectl describe pod calc-app-6f6d95bb9c-229zh -n demo
Events:
  Warning  FailedScheduling  15s   default-scheduler  0/1 nodes are available: 1 Too many pods.
           preemption: 0/1 nodes are available: 1 No preemption victims found for incoming pod.
```
Поды, которым не нашлось места, остаются в `Pending` с событием
`FailedScheduling`: scheduler не может назначить их ни на одну ноду и
периодически пробует снова. Как только место появится (освободятся ресурсы
или добавится нода), они будут запланированы. Здесь упёрлись в лимит подов
на ноду (`pods: 110`); при больших `requests` была бы причина `Insufficient cpu`.

## Задание 6. Self-healing

- Опишите, что вы наблюдали после удаления пода (со скриншотом `-w`):
```
$ kubectl delete pod calc-app-6f4d77fd67-f2wt6 -n demo

$ kubectl get pods -n demo -w
NAME                        READY   STATUS              RESTARTS   AGE
calc-app-6f4d77fd67-f2wt6   1/1     Running             0          27s
calc-app-6f4d77fd67-ffr4v   1/1     Running             0          27s
calc-app-6f4d77fd67-vnxkr   1/1     Running             0          27s
calc-app-6f4d77fd67-f2wt6   1/1     Terminating         0          28s
calc-app-6f4d77fd67-5fzds   0/1     Pending             0          0s
calc-app-6f4d77fd67-5fzds   0/1     ContainerCreating   0          0s
calc-app-6f4d77fd67-5fzds   1/1     Running             0          0s
calc-app-6f4d77fd67-f2wt6   0/1     Error               0          61s
```
Сразу после удаления старый под ушёл в `Terminating`, а ReplicaSet в ту же
секунду создал замену `calc-app-6f4d77fd67-5fzds`: `Pending → ContainerCreating
→ Running`. Итог - снова 3 пода, но у нового другое имя и другой IP
(`10.244.0.80` вместо `10.244.0.79`):
```
NAME                        READY   STATUS    RESTARTS   AGE   IP
calc-app-6f4d77fd67-5fzds   1/1     Running   0          40s   10.244.0.80
calc-app-6f4d77fd67-ffr4v   1/1     Running   0          68s   10.244.0.77
calc-app-6f4d77fd67-vnxkr   1/1     Running   0          68s   10.244.0.78
```
(Старый под завершился со статусом `Error` примерно через 30 с: Flask-процесс
с PID 1 не обрабатывает SIGTERM, поэтому kubelet убил его SIGKILL по
истечении `terminationGracePeriodSeconds`.)

- Что изменилось в колонке RESTARTS у crash-demo? Что такое CrashLoopBackOff?
```
$ kubectl get pod crash-demo -n demo        # через ~30 с
crash-demo   1/1     Running   2 (15s ago)   32s
$ kubectl get pod crash-demo -n demo        # через ~65 с
crash-demo   0/1     Error     2 (48s ago)   65s
$ kubectl get pod crash-demo -n demo        # через ~100 с
crash-demo   0/1     Error     3 (65s ago)   98s
```
Счётчик RESTARTS растёт (2 → 3 …): процесс падает с кодом 1, и kubelet по
`restartPolicy: Always` перезапускает контейнер в том же поде (под тот же,
имя и IP не меняются). В событиях - `Back-off restarting failed container
crash-demo`. **CrashLoopBackOff** - состояние, когда контейнер постоянно
падает, а kubelet перезапускает его с растущей паузой
(10 с, 20 с, 40 с … до 5 мин), чтобы не перегружать ноду.

Хронология (`kubectl get events -n demo --sort-by=.lastTimestamp`):
```
Normal    Killing     pod/calc-app-6f4d77fd67-...   Stopping container calc-app
Normal    Scheduled   pod/crash-demo                Successfully assigned demo/crash-demo to minikube
Normal    Pulling     pod/crash-demo                Pulling image "python:3.12-slim"
Normal    Pulled      pod/crash-demo                Successfully pulled image "python:3.12-slim" in 7.404s
Normal    Created     pod/crash-demo                Container created
Normal    Started     pod/crash-demo                Container started
Warning   BackOff     pod/crash-demo                Back-off restarting failed container crash-demo in pod crash-demo_demo(...)
```

- Кто восстанавливает под, а кто — контейнер? (ответ одной фразой)
Под пересоздаёт ReplicaSet-контроллер в kube-controller-manager (следит за
числом реплик), а упавший контейнер внутри существующего пода перезапускает
kubelet на ноде согласно `restartPolicy`.

Граница самовосстановления:
```
$ kubectl delete deployment calc-app -n demo
$ kubectl get pods -n demo
calc-app-6f4d77fd67-j4mfr   1/1     Terminating   0          4m4s
calc-app-6f4d77fd67-wf4ct   1/1     Terminating   0          2m43s
calc-app-6f4d77fd67-xdftf   1/1     Terminating   0          4m5s
$ kubectl get deploy,rs -n demo
No resources found in demo namespace.
```
После удаления Deployment ничего не восстановилось: вместе с ним каскадно
удалился ReplicaSet, и желаемое состояние теперь - приложения нет.
Kubernetes восстанавливает не всё подряд, а именно desired state.
`kubectl apply -f deployment.yaml` вернул приложение (3/3).

## Задание 7. Разбор и закрепление

Блиц-опрос:

1. **Чем Pod отличается от контейнера?** Контейнер - изолированный процесс
   из образа. Pod - минимальная единица Kubernetes: обёртка над одним или
   несколькими контейнерами с общим сетевым пространством (один IP, общий
   localhost), общими томами и единым жизненным циклом на одной ноде.
2. **Зачем нужен ReplicaSet, если есть Deployment?** ReplicaSet поддерживает
   заданное число подов одной версии шаблона. Deployment управляет
   ReplicaSet'ами: создаёт новый при изменении шаблона, делает rolling update
   и хранит старые для отката.
3. **Почему нельзя обращаться к подам напрямую по IP?** Поды эфемерны: при
   пересоздании, масштабировании или обновлении IP меняется. К тому же подов несколько и нужна
   балансировка. Стабильный адрес и DNS-имя даёт Service.
4. **Что такое desired state и кто его поддерживает?** Желаемое состояние,
   описанное в манифестах и сохранённое через API server в etcd. Контроллеры
   (в kube-controller-manager - Deployment, ReplicaSet и др.), scheduler и
   kubelet в цикле сравнивают фактическое состояние с желаемым и устраняют
   расхождения (reconciliation loop).
5. **Что изолирует namespace, а что — нет?** Изолирует имена объектов
   (в разных namespace может быть по `calc-app`), область RBAC-прав,
   ResourceQuota/LimitRange, удобно удалять всё разом. Не изолирует сеть
   (по умолчанию поды из разных namespace видят друг друга - нужен
   NetworkPolicy), ноды и их ресурсы, а также кластерные объекты
   (Node, PersistentVolume, Namespace, ClusterRole).
6. **Под не стартует. Три команды диагностики:**
   `kubectl describe pod <под>` (Events: ImagePullBackOff, FailedScheduling...),
   `kubectl logs <под>` (и `--previous` для упавшего контейнера),
   `kubectl get events -n <ns> --sort-by=.lastTimestamp`.

Практический чек-лист - выполнены все 12 команд: `get nodes`, `run`,
`apply deployment`, `get pods -w`, `describe pod`, `logs`, `exec`,
`port-forward`, `apply service`, `scale`, `delete pod`,
`rollout status/history`. Уборка: `kubectl delete namespace demo` →
`kubectl get all -n demo` → `No resources found in demo namespace.`

### Домашнее задание

Манифест — [deployment-hw.yaml](deployment-hw.yaml).

1. **resources.** У пода появились
   `Requests: cpu 100m, memory 64Mi` и `Limits: cpu 200m, memory 128Mi`.
   Scheduler теперь планирует под только на ноду, где свободно (allocatable
   минус сумма requests) не меньше 100m CPU и 64Mi памяти. В
   `kubectl describe node minikube` выросли Allocated resources:
   ```
   Resource           Requests    Limits
   cpu                1150m (9%)  700m (5%)
   memory             412Mi (2%)  604Mi (3%)
   ```
   (850m системных + 3 × 100m наших). Без requests поды бесплатны для
   scheduler'а и могут переподписать ноду; с requests видно, сколько ещё
   влезет, а limits не дают одному поду съесть всю ноду (CPU - throttling,
   память - OOMKilled).
2. **livenessProbe.**
   ```
   Liveness: http-get http://:5000/health delay=5s timeout=1s period=10s successThreshold=1 failureThreshold=3
   ```
   `restartPolicy` срабатывает, только когда процесс *завершился*. Liveness
   probe ловит случай, когда процесс жив, но приложение не работает
   (зависло, deadlock, не отвечает): после 3 неудачных проверок `/health`
   kubelet сам перезапустит контейнер.
3. **Перевод в namespace `production`.** Создать namespace
   (`kubectl create namespace production`); в `deployment.yaml` и
   `service.yaml` заменить `metadata.namespace: demo` на `production`; во всех
   командах `-n demo` → `-n production`; DNS-имя изнутри кластера станет
   `calc-app.production`. `nodePort: 30500` уникален на весь кластер, поэтому
   если сервис в `demo` остаётся, в `production` нужен другой nodePort.
   Selector и labels менять не нужно — они действуют внутри namespace.

## Вывод

Desired state - это описание того, каким должен быть кластер (какой образ,
сколько реплик, какие порты), которое мы передаём в виде манифеста и которое
хранится в etcd. Kubernetes называют декларативной системой, потому что мы
описываем *что* хотим получить, а не *как* это сделать: контроллеры сами
постоянно сравнивают реальное состояние с желаемым и исправляют расхождения -
пересоздают удалённые поды, перезапускают упавшие контейнеры, обновляют
Endpoints при масштабировании.

---

**Самооценка по чек-листу** (`tasks/07-review.md`): 12 из 12 команд
выполнены без подглядывания.
