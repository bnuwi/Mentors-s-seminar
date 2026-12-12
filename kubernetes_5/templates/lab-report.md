# Отчёт по лабораторной работе № 5
## «Kubernetes. Сеть и безопасность»

**Студент:** Мельникова Виктория
**Группа:** МИНДА251
**Дата:** 06.12.2026

Окружение: WSL2, minikube (docker-драйвер, один узел), Kubernetes `v1.37.0`,
CNI kindnet (`kindest/kindnetd:v20260820`). Заполненные манифесты лежат рядом
с отчётом; Dockerfile игры для финального челленджа - в
[../game/](../game/).

---

## Задание 0. Проверка окружения

Перед стартом проверила главное для блока - исполняет ли CNI NetworkPolicy
(иначе по совету из задания 3 пришлось бы пересоздавать кластер с Calico).
Временный namespace, под-сервер, под-клиент, политика deny-all на ingress:
```
before: {"status":"ok"}
networkpolicy.networking.k8s.io/deny created
command terminated with exit code 28            ← curl по таймауту
after:  rc=28
```
kindnet этой версии политики исполняет - кластер пересоздавать не пришлось.

```
$ kubectl delete namespace demo                 # стек блока 4 (воспроизводится из kubernetes_4)
$ docker build -t calc-app:v5 app/ && docker build -t calc-audit:v1 app/audit/
$ minikube image load calc-app:v5 && minikube image load calc-audit:v1
$ docker pull curlimages/curl:8.10.1 && minikube image load curlimages/curl:8.10.1
$ kubectl create namespace demo

$ minikube image ls | grep -E "calc-app|calc-audit|curl"
docker.io/library/calc-audit:v1
docker.io/library/calc-app:v5
...
docker.io/curlimages/curl:8.10.1
$ kubectl get ns demo
NAME   STATUS   AGE
demo   Active   0s
```

## Задание 1. Плоская сеть

Манифесты - [audit-deployment.yaml](audit-deployment.yaml),
[audit-service.yaml](audit-service.yaml), [deployment-v5.yaml](deployment-v5.yaml),
[service.yaml](service.yaml), [tester-pod.yaml](tester-pod.yaml).
```
$ kubectl get pods,svc -n demo -o wide
pod/calc-app-756cb59c6b-9nxvc    1/1     Running   0     1s    10.244.0.75
pod/calc-app-756cb59c6b-sn8xl    1/1     Running   0     1s    10.244.0.76
pod/calc-audit-f899c4df5-wwvxv   1/1     Running   0     1s    10.244.0.74
pod/tester                       1/1     Running   0     1s    10.244.0.77
service/calc-app     ClusterIP   10.102.127.149   80/TCP     app=calc
service/calc-audit   ClusterIP   10.98.244.15     5000/TCP   app=calc-audit

$ curl "http://localhost:5000/calc?op=mul&a=6&b=7"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":42.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-756cb59c6b-9nxvc","last_delivery_ok":true}
```

Из пода tester:
```
$ curl http://calc-audit:5000/count
{"count":1,"hostname":"calc-audit-f899c4df5-wwvxv"}
$ curl http://calc-audit:5000/last
{"last":["2026-12-06T15:21:08 calc-app-756cb59c6b-9nxvc mul 6.0 7.0 = 42.0"]}
$ curl "http://calc-app/calc?op=add&a=1&b=1"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":2.0}
$ curl http://calc-audit:5000/last
{"last":["2026-12-06T15:21:08 calc-app-756cb59c6b-9nxvc mul 6.0 7.0 = 42.0","2026-12-06T15:21:08 calc-app-756cb59c6b-9nxvc add 1.0 1.0 = 2.0"]}
```
И не только читать - можно подделать журнал:
```
$ curl -X POST -H "Content-Type: application/json" \
    -d '{"line":"2026-12-06T00:00:00 calc-app-fake add 0 0 = 1000000"}' http://calc-audit:5000/record
{"count":3,"stored":true}
$ curl http://calc-audit:5000/last
{"last":[..., "2026-12-06T00:00:00 calc-app-fake add 0 0 = 1000000"]}
```

1. Из tester я смогла прочитать аудит и добавить свою запись. Для этого хватило адреса сервиса, порта и знания маршрутов API. Приложение не запрашивало авторизацию, а сетевых ограничений ещё не было.
2. Оба пода находятся в demo. DNS дополняет короткое имя calc-audit доменом namespace, поэтому указывать весь адрес не пришлось.
3. Если бы такой доступ получила игра, через неё можно было бы читать чужие вычисления и добавлять в журнал вымышленные записи. По журналу уже нельзя было бы понять, какие запросы действительно прошли через калькулятор.
## Задание 2. Двухзвенка: карта трафика

```
                    (port-forward / ingress)
  браузер ─────────────► Service calc-app :80 ──► поды app=calc :5000
                                                      │
                            после КАЖДОГО /calc:      │ POST http://calc-audit:5000/record
                            (env AUDIT_URL)           │ (сначала DNS-запрос к kube-dns :53)
                                                      ▼
                                  Service calc-audit :5000 ──► под app=calc-audit :5000
                                                                 │
                                                                 └─ сам никуда не ходит
                                                                    (только отвечает; записи в памяти)
  все поды ──► kube-dns (kube-system, CoreDNS) :53 UDP/TCP - резолв имён
```
- браузер → Service `calc-app`, порт 80 (→ под 5000);
- calc-app → Service `calc-audit`, порт 5000, `POST /record` (функция
  `send_audit`, адрес из env `AUDIT_URL`); перед этим - DNS к kube-dns:53;
- calc-audit → никуда (только принимает запросы).

```
до:                  {"count":3,"hostname":"calc-audit-f899c4df5-wwvxv"}
после 3 запросов:    {"count":6,"hostname":"calc-audit-f899c4df5-wwvxv"}
$ kubectl delete pod -l app=calc-audit -n demo
после рестарта audit: {"count":0,"hostname":"calc-audit-f899c4df5-w4vds"}
```

1. **Почему калькулятор не падает без audit?** В `send_audit`
   (`app/app.py`) отправка завёрнута в `try ... except Exception as e:
   last_audit.update(ok=False, detail=str(e))` с `timeout=2`: ошибка
   доставки только запоминается для `/audit-status`, а вычисление всё равно
   возвращается. Аудит должен быть надёжным: либо отказать в операции, если её нельзя записать, либо сохранить запись локально/в очередь и доставить позже с
   повторами, плюс алерт на рост недоставленных записей.
2. **Что снаружи, что внутри?** Снаружи - только калькулятор, audit -
   строго внутренний. Оба сервиса `ClusterIP`: для calc это значит
   "публикуется через ingress/port-forward", для audit - "только изнутри
   кластера", и ни NodePort, ни Ingress-правила к audit нет. Но задание 1
   показало: внутренний ClusterIP открыт всем подам кластера - тип
   Service разграничивает внешний и внутренний мир, а не поды между собой.
   Это и делают NetworkPolicy.

## Разминка 1. DNS-сафари

```
$ kubectl exec deploy/calc-app -n demo -- python -c "import socket; ..."
calc-audit 10.98.244.15
calc-audit.demo 10.98.244.15
calc-audit.demo.svc.cluster.local 10.98.244.15
kubernetes.default.svc 10.96.0.1

$ kubectl get pods -n demo -o wide          $ kubectl get svc -n demo
calc-app-756cb59c6b-9nxvc   10.244.0.75     calc-app     ClusterIP   10.102.127.149   80/TCP
calc-app-756cb59c6b-sn8xl   10.244.0.76     calc-audit   ClusterIP   10.98.244.15     5000/TCP
calc-audit-f899c4df5-w4vds  10.244.0.78
tester                      10.244.0.77

$ kubectl get svc kubernetes -n default     $ kubectl get endpoints kubernetes -n default
kubernetes   ClusterIP   10.96.0.1   443/TCP    kubernetes   192.168.49.2:8443

$ cat /etc/resolv.conf                      # в поде calc
search demo.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
options ndots:5
```

1. **Одинаково ли резолвятся короткое и полное имя?** Да, все три формы дают
   `10.98.244.15`: короткое имя дополняется search-доменами из
   `resolv.conf`. Короткое имя работает только из того же namespace,
   `calc-audit.demo` - из любого.
2. **IP сервиса vs IP пода.** IP подов (`10.244.0.x`) - реальные адреса из
   сети подов, у каждого пода свой, и они меняются при пересоздании (audit
   был `.74`, после рестарта стал `.78`). IP сервиса (`10.98.244.15`, сеть
   `10.96.0.0/12`) - виртуальный: не принадлежит никакому интерфейсу,
   стабилен всё время жизни Service, а kube-proxy перенаправляет его на
   текущие поды.
3. **`kubernetes.default.svc`** → `10.96.0.1` - сервис самого API-сервера
   (endpoint `192.168.49.2:8443`). По этому имени поды обращаются к API кластера
   с токеном ServiceAccount, не зная адреса control plane.

## Задание 3. NetworkPolicy default-deny

Манифест - [np-default-deny.yaml](np-default-deny.yaml) (`podSelector: {}`,
`policyTypes: [Ingress]`).

До:
```
$ curl -s http://localhost:5000/health
{"status":"ok"}
$ kubectl exec tester -n demo -- curl -s -m 3 http://calc-audit:5000/count
{"count":0,"hostname":"calc-audit-f899c4df5-w4vds"}
```
После:
```
$ kubectl get networkpolicy -n demo
NAME                   POD-SELECTOR   AGE
default-deny-ingress   <none>         0s

$ kubectl exec tester -n demo -- curl -sS -m 3 http://calc-audit:5000/count
curl: (28) Connection timed out after 3076 milliseconds
command terminated with exit code 28
$ kubectl exec tester -n demo -- curl -sS -m 3 http://calc-app/health
curl: (28) Connection timed out after 3075 milliseconds
command terminated with exit code 28
$ curl -sS -m 3 http://localhost:5000/health          # старый port-forward
{"status":"ok"}
$ curl -sS -m 3 http://localhost:5000/health          # НОВЫЙ port-forward, открытый после политики
{"status":"ok"}

$ kubectl describe networkpolicy default-deny-ingress -n demo
Spec:
  PodSelector:     <none> (Allowing the specific traffic to all pods in this namespace)
  Allowing ingress traffic:
    <none> (Selected pods are isolated for ingress connectivity)
  Not affecting egress traffic
  Policy Types: Ingress
```
Оба запроса tester'а упали, а port-forward продолжал работать - и старый, и
открытый заново.

1. **Почему port-forward работает при default-deny?** Трафик port-forward
   идёт не по сети подов: `kubectl` → API-сервер → kubelet → container
   runtime, и уже containerd открывает соединение на `localhost:5000`
   внутри сетевого пространства самого пода. До CNI-фильтра такой трафик не доходит -
   для пода это локальное соединение, а не входящее от другого пода.
   Поэтому port-forward удобен для отладки, но ничего не говорит о том,
   доступен ли сервис по сети.
2. **Почему запрос tester'а «входящий»?** Направление считается относительно
   пода, к которому применена политика. Политика выбрала все поды
   namespace, в том числе audit; для audit соединение от tester -
   входящее (ingress). Для tester то же соединение - исходящее (egress),
   но egress мы не ограничивали, поэтому tester отправил пакет, а
   отбросили его на стороне audit.
3. **Как проверить, что политики реально применяются?** Не по
   `kubectl get networkpolicy`, а поднять клиентский под и сервер, проверить соединение до политики и после - как я сделала в задании 0 и здесь (таймаут = исполняется). Дополнительно еще посмотреть, какой CNI стоит (`kubectl get ds -n kube-system`), и
   поддерживает ли он NetworkPolicy; в бою - автоматические тесты
   связности.

## Задание 4. Разрешаем ровно то, что нужно

Манифесты - [np-allow-calc.yaml](np-allow-calc.yaml) (поды `app: calc`,
`ingress: [{}]`) и [np-allow-audit.yaml](np-allow-audit.yaml) (поды
`app: calc-audit`, `from: podSelector app: calc`, порт 5000).

```
$ kubectl exec tester -n demo -- curl -s -m 3 http://calc-app/health    # до allow-calc
command terminated with exit code 28
$ kubectl apply -f np-allow-calc.yaml
$ curl -s -m 3 http://localhost:5000/health
{"status":"ok"}
```
**Шаг 2. До allow-audit:**
```
$ curl -s "http://localhost:5000/calc?op=add&a=5&b=5"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":10.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"<urlopen error timed out>","hostname":"calc-app-756cb59c6b-9nxvc","last_delivery_ok":false}
```
Калькулятор отвечает, а запись в audit потеряна - снаружи ничего не видно.

**Шаг 3. После allow-audit:**
```
$ kubectl apply -f np-allow-audit.yaml
$ curl -s "http://localhost:5000/calc?op=add&a=6&b=6"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":12.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-756cb59c6b-9nxvc","last_delivery_ok":true}
```
**Шаг 4. Посторонним закрыто:**
```
$ kubectl exec tester -n demo -- curl -sS -m 3 http://calc-audit:5000/count
curl: (28) Connection timed out after 3075 milliseconds
$ kubectl exec tester -n demo -- curl -s -m 3 http://calc-app/health
{"status":"ok"}

$ kubectl get networkpolicy -n demo
NAME                    POD-SELECTOR     AGE
allow-audit-from-calc   app=calc-audit   9s
allow-calc-ingress      app=calc         15s
default-deny-ingress    <none>           38s
```

1. **Что связывает политику с подами?** С **защищаемыми** подами - верхний
   `spec.podSelector` (`app: calc-audit`): к ним применяется политика. С
   **разрешёнными источниками** - селекторы внутри `ingress.from`
   (`podSelector: app: calc`). Политики аддитивны: под, выбранный хоть одной
   политикой, изолирован, а разрешено объединение всех правил. При опечатке
   в метке источника (`app: calc-app` вместо `calc`) правило ни с кем не
   совпадёт: audit останется изолированным, калькулятор - без доступа, а
   ошибок никто не покажет - `apply` пройдёт, только `/audit-status`
   станет `false`.
2. **Почему в allow-calc не нужен `from`, а в allow-audit нужен?**
   Калькулятор - публичный фронт: к нему должны ходить все (пользователи
   через ingress/NodePort, другие сервисы), правило `{}` без `from`
   означает из любого источника. Audit - внутренний, к нему законно ходит
   только калькулятор, поэтому источник перечисляется явно; без `from` любой
   под снова мог бы читать и подделывать журнал.
3. **Кто может назначить метку `app: calc` постороннему поду и как
   помешать?** Любой, у кого есть права `create pods` или `patch/update pods`
   (`kubectl label`) в namespace demo - разработчики, CI, учётки с широкими ролями, 
   а также кто угодно, кто может создать Deployment/Job с таким шаблоном. 
   Помешать: строгий RBAC (выдавать права на поды и рабочие нагрузки только тем, кому нужно),
   admission-политики, разделение на namespace (`namespaceSelector`
   + метки namespace, которые меняет только админ), а для настоящей
   аутентификации - mTLS с идентичностью сервиса (service mesh), а не
   сетевые метки.

## Разминка 2. Метка-пропуск

```
$ kubectl label pod tester -n demo app=calc --overwrite
pod/tester labeled
$ kubectl exec tester -n demo -- curl -s -m 3 http://calc-audit:5000/count
{"count":1,"hostname":"calc-audit-f899c4df5-w4vds"}           
$ kubectl get endpoints calc-app -n demo
calc-app   10.244.0.75:5000,10.244.0.76:5000,10.244.0.77:5000  

$ kubectl label pod tester -n demo app=tester --overwrite
$ kubectl exec tester -n demo -- curl -sS -m 3 http://calc-audit:5000/count
curl: (28) Connection timed out after 3002 milliseconds
$ kubectl get endpoints calc-app -n demo
calc-app   10.244.0.75:5000,10.244.0.76:5000

$ kubectl auth can-i patch pods -n demo                                          # я (admin)
yes
$ kubectl auth can-i patch pods -n demo --as=system:serviceaccount:demo:default  # обычный под
no
```
Побочный эффект, которого нет в задании: с меткой `app=calc` tester попал и
в endpoints сервиса `calc-app` - то есть начал бы получать **трафик
пользователей** калькулятора.

1. **Почему мгновенно, без пересоздания пода?** Метки - это изменяемые
   метаданные объекта в API. CNI (kindnet) следит за подами и политиками
   через API и при изменении меток пересчитывает правила фильтрации на узле
   (для IP tester'а). Сам под и его сетевой интерфейс при этом не меняются -
   меняется только то, какие правила к его IP применяются (то же с
   endpoints Service).
2. **Кто может поменять метку чужого пода и чем ограничить?** Тот, у кого
   есть `patch`/`update` на `pods` в этом namespace (или кластерные роли
   вроде `edit`/`admin`/`cluster-admin`). Ограничение: RBAC - не выдавать
   `patch pods` широко (обычному сервис-аккаунту, как видно, нельзя),
   admission-политики на изменение защитных меток, аудит API-сервера
   (кто менял метки), разделение по namespace.
3. **NetworkPolicy без RBAC на поды - замок или заборчик?** **Заборчик.**
   Политика доверяет меткам, а метку может переписать любой, у кого есть
   права на поды. Сеть закрыта ровно настолько, насколько закрыт RBAC на
   изменение подов и меток; надёжная защита - это сеть + RBAC + admission
   вместе.

## Задание 5. Игровой сервер 2048

```
$ docker build -t game-2048:v1 app/game/ && minikube image load game-2048:v1
```
Манифесты - [game-namespace.yaml](game-namespace.yaml) (`games`),
[game-deployment.yaml](game-deployment.yaml) (`game-2048:v1`, порт 80),
[game-service.yaml](game-service.yaml) (NodePort):
```
$ kubectl get pods,svc -n games
pod/game-2048-9bc866c7f-wkj68   1/1     Running   0          1s
service/game-2048   NodePort   10.105.239.22   <none>        80:32240/TCP   1s

$ minikube service game-2048 -n games --url
http://127.0.0.1:45041
$ curl -s http://127.0.0.1:45041/ | grep -iE "<title>|game-container"
  <title>2048</title>
    <div class="game-container">
$ curl -s -o /dev/null -w "js: %{http_code}\n" http://127.0.0.1:45041/js/game_manager.js
js: 200
```
Скриншот был успешно забыт, поэтому повторно открыла игру 12 декабря через `kubectl -n games port-forward svc/game-2048 18480:80`. На этот момент уже была применена конфигурация из задания 13. Ниже оставила результаты сетевых проверок до этих изменений.

![Игра 2048 в Edge](2048.png)

**Часть 3. Злодейство** - из пода игры:
```
$ kubectl exec -n games deploy/game-2048 -- wget -qO- -T 3 http://calc-audit.demo:5000/count
wget: download timed out
command terminated with exit code 1
$ kubectl exec -n games deploy/game-2048 -- wget -qO- -T 3 http://calc-app.demo/health
{"status":"ok"}
```
Что ещё видно из пода игры (заготовка для финального челленджа):
```
uid=0(root) gid=0(root) groups=0(root),1(bin),2(daemon),3(sys),...
ca.crt  namespace  token                       ← токен API смонтирован
интернет: доступен                             ← wget https://example.com
```

1. У calc-audit в правиле from указан только podSelector. Он выбирает поды с меткой app=calc в том же namespace, то есть в demo. Игра запущена в games, поэтому запрос к аудиту не прошёл. У калькулятора источник не ограничен, и на /health я получила ответ.
2. Страницу и скрипты отдаёт nginx. Дальше игра работает в браузере, поэтому ей не нужны соединения с калькулятором или аудитом.
3. В games я могу отдельно настроить сетевые правила, права и требования к подам. Само разделение по namespace сеть не закрывает. Это видно по второму wget.

## Задание 6. Egress

```
$ kubectl exec deploy/calc-app -n demo -- python -c "import urllib.request; print(urllib.request.urlopen('https://example.com', timeout=3).status)"
200                                                ← до политики
```
Манифест - [np-egress-calc.yaml](np-egress-calc.yaml) (`policyTypes: [Egress]`;
DNS: `namespaceSelector: {}`, 53/UDP+TCP; audit: `podSelector app: calc-audit`,
5000).
```
$ kubectl apply -f np-egress-calc.yaml
$ kubectl exec deploy/calc-app -n demo -- python -c "...urlopen('https://example.com', timeout=3)..."
urllib.error.URLError: <urlopen error timed out>
$ ... urlopen('http://game-2048.games/', timeout=3) ...
urllib.error.URLError: <urlopen error timed out>          ← и в другой namespace тоже нельзя

$ curl -s "http://localhost:5000/calc?op=add&a=7&b=7"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":14.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-756cb59c6b-9nxvc","last_delivery_ok":true}
```

**Шаг 4. Без DNS-правила:**
```
$ curl -s "http://localhost:5000/calc?op=add&a=8&b=8"
{"hostname":"calc-app-756cb59c6b-9nxvc","result":16.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"<urlopen error [Errno -3] Temporary failure in name resolution>","hostname":"calc-app-756cb59c6b-9nxvc","last_delivery_ok":false}

# тот же audit по IP сервиса (без DNS) - доступен:
$ kubectl exec deploy/calc-app -n demo -- python -c "...urlopen('http://10.98.244.15:5000/count', timeout=3).read()"
b'{"count":2,"hostname":"calc-audit-f899c4df5-w4vds"}\n'
```
Вернула правило:
```
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200",...,"last_delivery_ok":true}
```

1. **Почему без DNS сломалась отправка в audit?** До соединения калькулятор
   должен узнать адрес: `AUDIT_URL` содержит имя `calc-audit`, и
   urllib сначала отправляет DNS-запрос к kube-dns (`10.96.0.10:53`, поды
   CoreDNS в `kube-system`). Это отдельный исходящий поток на порт 53,
   который тоже попадает под egress-политику. Без правила DNS запрос
   отброшен → `Temporary failure in name resolution` → до соединения с
   audit дело не доходит, хотя правило на `calc-audit:5000` есть (по IP
   сервиса доступ работал). DNS - первое, что ломают egress-политикой.
2. У калькулятора остались только разрешённые направления. Так я ограничила, куда он может отправлять данные. Полной гарантии это не даёт. Например, отдельно стоит проверить, каким DNS-серверам разрешены запросы.
3. **Остался ли интернет у tester?** Да:
   ```
   $ kubectl exec tester -n demo -- curl -s -o /dev/null -w "%{http_code}" -m 5 https://example.com
   200
   ```
   Политика `calc-egress` выбирает только поды `app: calc`. Под, не выбранный
   ни одной egress-политикой, ничем не ограничен в исходящих. Чтобы закрыть всех,
   нужен default-deny на Egress для всего namespace (`podSelector: {}`,
   `policyTypes: [Egress]`).

## Задание 7. ServiceAccount

```
$ kubectl exec tester -n demo -- ls /var/run/secrets/kubernetes.io/serviceaccount/
ca.crt
namespace
token
```
Шаг 2 - список подов с токеном учётки default:
```
$ curl -s --cacert $CA -H "Authorization: Bearer $TOKEN" https://kubernetes.default.svc/api/v1/namespaces/demo/pods
{
  "kind": "Status",
  "apiVersion": "v1",
  "metadata": {},
  "status": "Failure",
  "message": "pods is forbidden: User \"system:serviceaccount:demo:default\" cannot list resource \"pods\" in API group \"\" in the namespace \"demo\"",
  "reason": "Forbidden",
  "details": {
    "kind": "pods"
  },
  "code": 403
}
```
Шаг 3 - что вообще можно (`selfsubjectrulesreviews`):
```
"resourceRules": [
  {"verbs": ["get","list","watch"], "apiGroups": ["certificates.k8s.io"], "resources": ["clustertrustbundles"]},
  {"verbs": ["create"], "apiGroups": ["authorization.k8s.io"], "resources": ["selfsubjectaccessreviews","selfsubjectrulesreviews"]},
  ...
```
И «кто я» (`selfsubjectreviews`):
```
"userInfo": {
  "username": "system:serviceaccount:demo:default",
  "groups": ["system:serviceaccounts", "system:serviceaccounts:demo", "system:authenticated"],
  "extra": {"authentication.kubernetes.io/node-name": ["minikube"], ...}
```
Содержимое токена (payload JWT, раскодировала на хосте):
```
{"iss": "https://kubernetes.default.svc.cluster.local", "sub": "system:serviceaccount:demo:default",
 "aud": ["https://kubernetes.default.svc.cluster.local"], "exp": 1828106452, "iat": 1796570452}
{"namespace": "demo", "node": {"name": "minikube", ...}, "pod": {"name": "tester", "uid": "442d43ac-..."},
 "serviceaccount": {"name": "default", "uid": "6ab826f5-..."}, "warnafter": 1796574059}
```

1. Даже с ответом Forbidden под уже смог представиться API-серверу как default. Если позже этой учётной записи дадут роль, новые права получат и остальные поды с той же учёткой. Калькулятору доступ к API вообще не нужен.
2. **Как отключить автомонтирование?** Поле
   `automountServiceAccountToken: false` в `spec` пода. Его же можно поставить на сам
   ServiceAccount - тогда по умолчанию без токена будут все поды этой учётки.
3. **Откуда API-сервер узнал, кто пришёл?** Токен - подписанный JWT. В нём
   самом записано, кто это (`sub: system:serviceaccount:demo:default`), для
   какого пода, узла и учётки (с UID) и до какого времени он действует.
   API-сервер проверяет подпись своим ключом сервис-аккаунтов (выпустил
   токен он сам через TokenRequest для kubelet), срок, аудиторию (`aud`) и
   то, что под и учётка с такими UID ещё существуют. После этого запрос
   выполняется от имени этой учётки и её групп, а авторизацию решает RBAC.

## Задание 8. RBAC

Манифесты - [sa.yaml](sa.yaml) (`reader`), [role.yaml](role.yaml)
(`pod-reader`: `pods`, `get, list`), [rolebinding.yaml](rolebinding.yaml)
(`reader-binding`: SA `demo/reader` → Role `pod-reader`),
[api-explorer.yaml](api-explorer.yaml) (`serviceAccountName: reader`).
```
$ kubectl auth can-i list pods --as=system:serviceaccount:demo:reader -n demo
yes
$ kubectl auth can-i list secrets --as=system:serviceaccount:demo:reader -n demo
no

$ kubectl get pod api-explorer -n demo -o jsonpath='{.spec.serviceAccountName}'
reader
```
Из пода api-explorer:
```
$ curl ... https://kubernetes.default.svc/api/v1/namespaces/demo/pods
api-explorer
calc-app-756cb59c6b-9nxvc
calc-app-756cb59c6b-sn8xl
calc-audit-f899c4df5-w4vds
tester

$ curl ... https://kubernetes.default.svc/api/v1/namespaces/demo/secrets
{
  "kind": "Status",
  "apiVersion": "v1",
  "metadata": {},
  "status": "Failure",
  "message": "secrets is forbidden: User \"system:serviceaccount:demo:reader\" cannot list resource \"secrets\" in API group \"\" in the namespace \"demo\"",
  "reason": "Forbidden",

$ curl ... /api/v1/namespaces/games/pods
pods is forbidden: User "system:serviceaccount:demo:reader" cannot list resource "pods" in API group "" in the namespace "games"
$ curl -X DELETE ... /api/v1/namespaces/demo/pods/tester
delete pod: 403
```

1. **Из каких трёх объектов собирается право и что, если удалить каждый?**
   **ServiceAccount** (кто), **Role** (что можно: ресурсы + глаголы),
   **RoleBinding** (кому выдана роль). Проверила удаление по одному:
   ```
   == без RoleBinding
   can-i: no
   API: 403                                   ← роль есть, но никому не выдана
   == без Role
   can-i: no - rbac: RBAC: role.rbac.authorization.k8s.io "pod-reader" not found
   binding остался: pod-reader                ← привязка ссылается на пустоту
   == без ServiceAccount
   can-i: yes                                 ← impersonation проверяет только RBAC по имени
   через 0с:  ... 200                         ← кэш аутентификации API-сервера
   через 15с: "message": "Unauthorized", "code": 401
   через 30с: "message": "Unauthorized", "code": 401
   SA создан заново (новый UID), старый токен: 401
   новый под api-explorer: 200
   ```
   Без Binding или Role - `403 Forbidden` (аутентификация есть, прав нет).
   Без ServiceAccount - `401 Unauthorized`: токен привязан к UID учётки, и
   после удаления она не существует.
   Пересоздание SA с тем же именем старый токен не оживляет - нужен новый
   под. А вот `can-i --as=...` для удалённой учётки отвечает `yes`: RBAC
   хранит привязку по имени, и учётка с таким именем, созданная позже,
   сразу получит права.
2. **Role vs ClusterRole.** Role - объект namespace, её правила действуют
   только в этом namespace. ClusterRole - кластерный объект: правила для
   кластерных ресурсов и/или шаблон прав, который через ClusterRoleBinding 
   действует во всех namespace. Нам нужно читать поды только в `demo` - Role
   даёт ровно это и не даст случайно получить доступ к подам всего кластера
3. **Что говорит `can-i` без пода?** Права живут в кластере - в объектах
   RBAC в API, привязанных к идентичности (`system:serviceaccount:
   demo:reader`). Под лишь получает токен этой учётки; API-сервер на каждом
   запросе сам вычисляет, что ей можно. Поэтому права можно проверить,
   изменить и отозвать, не трогая поды, и они одинаковы для любого пода с
   этой учёткой.

## Разминка 3. can-i гольф

```
$ kubectl auth can-i --list --as=system:serviceaccount:demo:reader -n demo
Resources                                       Non-Resource URLs                      Resource Names   Verbs
selfsubjectreviews.authentication.k8s.io        []                                     []               [create]
selfsubjectaccessreviews.authorization.k8s.io   []                                     []               [create]
selfsubjectrulesreviews.authorization.k8s.io    []                                     []               [create]
clustertrustbundles.certificates.k8s.io         []                                     []               [get list watch]
pods                                            []                                     []               [get list]
                                                [/.well-known/openid-configuration/]   []               [get]
                                                [/api/*]                               []               [get]
                                                [/apis/*]                              []               [get]
                                                [/healthz]                             []               [get]
                                                [/version]                             []               [get]
                                                ...

$ kubectl auth can-i --list --as=system:serviceaccount:demo:default -n demo
... то же самое, но БЕЗ строки pods [get list]

$ kubectl auth can-i --list -n demo | head
Resources                                       Non-Resource URLs   Resource Names   Verbs
*.*                                             []                  []               [*]
                                                [*]                 []               [*]

$ kubectl auth can-i delete pods --as=system:serviceaccount:demo:reader -n demo
no
$ kubectl auth can-i create deployments --as=system:serviceaccount:demo:reader -n demo
no
$ kubectl auth can-i list secrets --as=system:serviceaccount:demo:reader --all-namespaces
no
```

1. **Чем `--list` для reader отличается от моего?** У reader - базовые права
   любого аутентифицированного (узнать о себе, discovery API, `/healthz`,
   `/version`) плюс ровно одна строка `pods [get list]`. У меня (контекст
   minikube = `cluster-admin`) - `*.*` и `[*]`: все глаголы на все ресурсы
   и URL. Разница учётки `default` и `reader` - та самая единственная
   строка `pods`.
2. **Одной командой «может ли читать secrets во ВСЕХ namespace»:**
   `kubectl auth can-i list secrets --as=system:serviceaccount:demo:reader
   --all-namespaces` (→ `no`; для меня `kubectl auth can-i list secrets -A`
   → `yes`).
3. **Где использовать can-i в бою:** проверка новых ролей перед выдачей, в
   CI как тесты RBAC-манифестов, при разборе инцидентов, при аудите учёток, перед выдачей прав человеку - чтобы не дать больше, чем нужно.

## Задание 9. Гигиена: автомонтирование токена

Кто ходит в `kubernetes.default.svc`: только api-explorer. calc-app,
calc-audit, tester и game-2048 к API не обращаются.

[deployment-v5.yaml](deployment-v5.yaml) - добавлено
`automountServiceAccountToken: false` в spec пода:
```
до: ca.crt namespace token
$ kubectl apply -f deployment-v5.yaml
$ kubectl exec deploy/calc-app -n demo -- ls /var/run/secrets/kubernetes.io/serviceaccount/
ls: cannot access '/var/run/secrets/kubernetes.io/serviceaccount/': No such file or directory
command terminated with exit code 2

$ curl -s "http://localhost:5000/calc?op=add&a=9&b=9"
{"hostname":"calc-app-7b8d8bbd78-cswgk","result":18.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-7b8d8bbd78-cswgk","last_delivery_ok":true}
```
Приложение ничего не заметило.

1. Оставила каждому приложению только те права, которые нужны для работы. Калькулятор продолжил считать и без токена.
2. Если понадобится читать поды, создам отдельный ServiceAccount, укажу его в serviceAccountName и подключу токен. Через Role и RoleBinding разрешу только нужные операции в demo. Затем проверю can-i и доступ к API с учётом egress.
3. Сейчас у default мало прав, но это может измениться. Если токен вообще не монтировать, приложение не получит его даже после изменения роли.

## Задание 10. securityContext

```
$ kubectl exec deploy/calc-app -n demo -- id
uid=0(root) gid=0(root) groups=0(root)
```
Манифест - [deployment-secure.yaml](deployment-secure.yaml):
`runAsNonRoot: true`, `runAsUser: 1000`, `runAsGroup: 1000`, `fsGroup: 1000`,
`seccompProfile: RuntimeDefault`, `readOnlyRootFilesystem: true`,
`allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, emptyDir в
`/data`.
```
$ kubectl exec deploy/calc-app -n demo -- id
uid=1000 gid=1000 groups=1000
$ kubectl exec deploy/calc-app -n demo -- touch /etc/test
touch: cannot touch '/etc/test': Read-only file system
command terminated with exit code 1

$ kubectl exec deploy/calc-app -n demo -- sh -c 'ls -ld /data; grep -E "^Cap(Eff|Prm|Bnd)|NoNewPrivs|Seccomp:" /proc/1/status'
drwxrwsrwx 2 root 1000 4096 Dec  6 15:27 /data
CapPrm:	0000000000000000
CapEff:	0000000000000000
CapBnd:	0000000000000000
NoNewPrivs:	1
Seccomp:	2

$ curl -s "http://localhost:5000/calc?op=add&a=1&b=2"
{"hostname":"calc-app-79d7978779-2vfgv","result":3.0}
$ curl -s http://localhost:5000/stats | grep -o '"count":[0-9]*'
"count":1
```
Все меры видны изнутри: capabilities пустые, `NoNewPrivs: 1`, `Seccomp: 2`
(режим filter).

**Шаг 4 - без emptyDir:** вместо JSON с ошибкой приложение отдало HTTP 500
(исключение не перехватывается). Traceback из лога пода:
```
$ curl -s -o /dev/null -w "HTTP %{http_code}\n" "localhost:5001/calc?op=add&a=1&b=2"
HTTP 500
  File "/app/app.py", line 124, in calc
  File "/app/app.py", line 46, in append_history
OSError: [Errno 30] Read-only file system: '/data'
```
Вернула том - `{"hostname":"calc-app-79d7978779-vzpql","result":3.0}`.

**Находка.** `deployment-secure.yaml` - отдельный полный манифест, и в нём не
было `automountServiceAccountToken: false` из задания 9. После его применения
токен вернулся в под (`ca.crt namespace token`). Добавила поле и в
`deployment-secure.yaml` - теперь снова `No such file or directory`. То есть
защитные настройки должны жить в одном манифесте, а не накатываться разными
файлами.

1. **Почему сломалось именно на записи истории? emptyDir vs PVC.** Вся
   корневая ФС только для чтения, а единственное, что приложение пишет, -
   `history.log` в `DATA_DIR=/data` (`os.makedirs` + `open(..., "a")`).
   Чтение кода, ответы на запросы и отправка в audit записи на диск не
   требуют - поэтому всё остальное работало. Том - это отдельная точка
   монтирования, на которую `readOnlyRootFilesystem` не распространяется.
   emptyDir живёт с подом (блок 4): история теряется при пересоздании и у
   каждой реплики своя. В бою: для временных файлов, кэша, `/tmp` -
   emptyDir; для данных, которые должны пережить под (история, БД), - PVC
   (через StatefulSet, если у каждой реплики свои данные) или вообще
   внешнее хранилище.
2. **Зачем `fsGroup`, если `runAsUser: 1000` задан?** `runAsUser` задаёт
   пользователя процесса, но не меняет владельца томов. `fsGroup` добавляет
   процессу дополнительную группу 1000 и делает тома доступными этой группе
   (kubelet меняет группу и ставит setgid - видно `drwxrwsrwx root 1000`).
   Проверила без `fsGroup`: emptyDir и так создаётся с правами `777`
   (`drwxrwxrwx root root`), и запись работает - для emptyDir он не
   обязателен. Без `fsGroup` сломались бы тома, которые создаются владельцем
   root с правами `755`: PVC (диски блока 4), Secret/ConfigMap с режимом
   `0440` и т.п. - процесс uid 1000 получил бы `Permission denied`.
3. **Что от чего защищает:**
   - **внутри приложения** (ограничивают, что сможет злоумышленник, получивший
     выполнение кода в процессе): non-root (нет прав root в контейнере -
     нельзя менять системные файлы, читать чужие файлы root),
     read-only ФС (нельзя подменить код, положить веб-шелл, скачать и
     сохранить инструменты, закрепиться);
   - **от побега из контейнера** (ограничивают ядро и привилегии): drop ALL
     , `allowPrivilegeEscalation: false`, seccomp RuntimeDefault. Non-root помогает и здесь: при побеге процесс окажется на узле не root'ом.

## Задание 11. Pod Security Standards

```
$ kubectl label namespace demo pod-security.kubernetes.io/enforce=restricted
Warning: existing pods in namespace "demo" violate the new PodSecurity enforce level "restricted:latest"
Warning: api-explorer (and 2 other pods): allowPrivilegeEscalation != false, unrestricted capabilities, runAsNonRoot != true, seccompProfile
namespace/demo labeled
$ kubectl describe namespace demo | grep pod-security
              pod-security.kubernetes.io/enforce=restricted
```
Уже работающие поды (api-explorer, calc-audit, tester) нарушают restricted,
но их не трогают - проверка идёт только при создании пода.

**Шаг 2 - «старый» манифест:**
```
$ kubectl apply -f deployment-v5.yaml
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "calc-app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "calc-app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "calc-app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "calc-app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
deployment.apps/calc-app configured

$ kubectl get pods -n demo -l app=calc
NAME                       READY   STATUS    RESTARTS   AGE
calc-app-fb9b9c7cf-88vrh   1/1     Running   0          41s          ← старые (secure) поды живы
calc-app-fb9b9c7cf-lp6xg   1/1     Running   0          40s
$ kubectl get rs -n demo -l app=calc
calc-app-7b8d8bbd78   1         0         0       98s                ← новый RS хочет 1 под, создать не может
calc-app-fb9b9c7cf    2         2         2       41s

$ kubectl describe rs calc-app-7b8d8bbd78 -n demo
  Warning  FailedCreate  9s  replicaset-controller  Error creating: pods "calc-app-7b8d8bbd78-jgcr9" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "calc-app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "calc-app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "calc-app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "calc-app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")

$ kubectl rollout status deployment/calc-app -n demo --timeout=5s
Waiting for deployment "calc-app" rollout to finish: 0 out of 2 new replicas have been updated...
error: timed out waiting for the condition
$ kubectl get deploy calc-app -n demo -o jsonpath='{.status.conditions}'
Available=True MinimumReplicasAvailable: Deployment has minimum availability.
ReplicaFailure=True FailedCreate: pods "calc-app-7b8d8bbd78-jgcr9" is forbidden: violates PodSecurity ...
```

**Шаг 3** - `deployment-secure.yaml` прошёл:
```
calc-app-fb9b9c7cf-88vrh     1/1     Running   0          59s
calc-app-fb9b9c7cf-lp6xg     1/1     Running   0          58s
calc-app-fb9b9c7cf    2         2         2       59s
```

**Шаг 4 - игры.** `kubectl apply -f game-deployment.yaml` →
`deployment.apps/game-2048 unchanged`, под работает: у namespace `games` нет
меток `pod-security.kubernetes.io/*` (`kubectl get ns games --show-labels` →
только `kubernetes.io/metadata.name=games`), значит действует уровень
кластера по умолчанию - `privileged`, то есть никакого контроля. Тот же
манифест в demo:
```
$ sed 's/namespace: games/namespace: demo/' game-deployment.yaml | kubectl apply --dry-run=server -f -
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "game" ...), unrestricted capabilities (...), runAsNonRoot != true (...), seccompProfile (...)
```
Он не прошёл бы: nginx запускается от root, без seccomp и с capabilities.
PSS действует по namespace - каждый нужно закрывать отдельно.

1. **Кто отклонил под и когда?** **API-сервер** - встроенный admission-
   контроллер PodSecurity, в момент создания объекта Pod, до записи в etcd. Контроллер
   ReplicaSet получил `forbidden` и записал событие `FailedCreate`; до
   kubelet под даже не дошёл. Сам Deployment (и ReplicaSet) API принял -
   PodSecurity проверяет только поды, а на рабочие нагрузки лишь
   предупреждает (`Warning: would violate`).
2. **enforce, audit, warn:** **enforce** - нарушающий под отклоняется;
   audit - под создаётся, нарушение пишется в аудит-лог API-сервера; 
   warn - под создаётся, клиент получает предупреждение в ответе (`Warning:` в kubectl, в том числе для Deployment/Job). В бою сначала `warn`/`audit`: в namespace уже работают
   десятки приложений, и enforce сразу сломал бы все, кто не соответствует,
   - причём не в момент включения, а позже, при рестартах, scale и
   выкатках. warn/audit показывают масштаб и список нарушителей без вреда;
   их чинят, и только когда предупреждений нет - включают enforce.
3. При обновлении возможно было бы пропустить ошибку. Deployment сохранился, старые поды ещё отвечали, а ReplicaSet уже не мог создать новые. Если старые поды остановятся, заменить их будет нечем. Поэтому после apply я бы проверила rollout status и события ReplicaSet. По той же причине нужно обновить шаблон calc-audit.

## Разминка 4. warn вместо enforce

```
$ kubectl label namespace games pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/audit=restricted
namespace/games labeled
$ kubectl run noisy -n games --image=curlimages/curl:8.10.1 --restart=Never -- sleep 3600
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "noisy" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "noisy" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "noisy" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "noisy" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
pod/noisy created
$ kubectl get pod noisy -n games
noisy   0/1     ContainerCreating   0          0s
$ kubectl get events -n games --field-selector reason=FailedCreate
(пусто - ничего не отклонено)
```
Под создан, но с предупреждением. Записи режима `audit` попадают в аудит-лог
API-сервера; в minikube он не включён (`/var/log/kubernetes` на узле нет),
поэтому их видно не было. Метки убрала.

1. **warn vs enforce для работающего прода:** warn ничего не ломает - поды
   создаются, а в ответ (и в вывод CI/kubectl) приходит список нарушений.
   enforce отклоняет нарушающие поды, и прод деградирует при первом же
   пересоздании подов. warn - диагностика, enforce - запрет.
2. **Почему warn/audit → недели → enforce:** сначала нужно узнать, кто
   нарушает: warn показывает это командам при каждом деплое, audit -
   собирает полный список, в том числе подов, созданных контроллерами без
   участия человека. Недели нужны, чтобы все приложения успели
   исправиться, а редкие нагрузки (CronJob раз в месяц, аварийные
   скрипты) - проявиться. Наоборот (сразу enforce) - это задание 12:
   ночное улучшение безопасности без проверки, и утром ничего не
   поднимается.

## Задание 12. Инцидент: «после обновления всё встало»

Как в задании 11 выяснилось, при живых старых подах rolling update
маскирует поломку Deployment. Поэтому, удалила Deployment калькулятора и применила `templates/broken/` целиком:
```
$ kubectl delete deployment calc-app -n demo
$ kubectl apply -f templates/broken/
networkpolicy.networking.k8s.io/allow-audit-from-calc configured
rolebinding.rbac.authorization.k8s.io/reader-binding configured
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "calc-app" ...
deployment.apps/calc-app created
```

**Уровень 1 - пода нет?**
```
$ kubectl get pods -n demo
api-explorer                 1/1     Running   0          3m9s
calc-audit-f899c4df5-w4vds   1/1     Running   0          9m
tester                       1/1     Running   0          9m26s
$ kubectl get deploy,rs -n demo -l app=calc
replicaset.apps/calc-app-6fc8649786   2         0         0       5s
$ kubectl describe rs -n demo -l app=calc
  Warning  FailedCreate  replicaset-controller  Error creating: pods "calc-app-6fc8649786-5v2ql" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (...), unrestricted capabilities (...), runAsNonRoot != true (...), seccompProfile (...)
```
В манифесте из всего securityContext - только `readOnlyRootFilesystem: true`.
И при этом **нет тома для `/data`**: даже пройдя PodSecurity, калькулятор
падал бы на каждом `/calc` с `Read-only file system` (задание 10, шаг 4), и
до отправки в audit дело бы не доходило. Исправила Deployment целиком: pod
securityContext (runAsNonRoot, runAsUser/Group, fsGroup, seccomp), container
securityContext (allowPrivilegeEscalation, drop ALL), emptyDir в `/data`,
`automountServiceAccountToken: false`:
```
$ kubectl apply -f broken-fixed/03-deployment-secure.yaml
deployment "calc-app" successfully rolled out
calc-app-fb9b9c7cf-6c5th   1/1     Running   0          1s
calc-app-fb9b9c7cf-cs9v7   1/1     Running   0          0s
```

**Уровень 2 - поды есть, audit не растёт?**
```
$ curl -s "http://localhost:5000/calc?op=add&a=1&b=1"
{"hostname":"calc-app-fb9b9c7cf-6c5th","result":2.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"<urlopen error timed out>","hostname":"calc-app-fb9b9c7cf-6c5th","last_delivery_ok":false}

$ kubectl describe networkpolicy allow-audit-from-calc -n demo
Spec:
  PodSelector:     app=calc-audit
  Allowing ingress traffic:
    To Port: 5000/TCP
    From:
      PodSelector: app=calc-app
$ kubectl get pods -n demo -l app=calc --show-labels
calc-app-fb9b9c7cf-6c5th   app=calc,pod-template-hash=fb9b9c7cf
calc-app-fb9b9c7cf-cs9v7   app=calc,pod-template-hash=fb9b9c7cf
```
`timed out` (а не `name resolution`) - DNS работает, пакеты отбрасываются по
дороге к audit. Политика пускает `app=calc-app`, а у калькулятора
`app=calc` (`calc-app` - имя Deployment, а не метка). Исправила:
```
$ kubectl apply -f broken-fixed/01-np-audit.yaml
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-fb9b9c7cf-6c5th","last_delivery_ok":true}
```

**Уровень 3 - API не отвечает автоматике?**
```
$ kubectl exec api-explorer -n demo -- curl ... /api/v1/namespaces/demo/pods
pods is forbidden: User "system:serviceaccount:demo:reader" cannot list resource "pods" in API group "" in the namespace "demo"
$ kubectl describe rolebinding reader-binding -n demo
Role:
  Kind:  Role
  Name:  pod-reader
Subjects:
  Kind            Name    Namespace
  ----            ----    ---------
  ServiceAccount  reader  kube-system
$ kubectl get sa -n kube-system reader
Error from server (NotFound): serviceaccounts "reader" not found
```
Роль выдана учётке `kube-system/reader`, которой нет; наша -
`demo/reader`. Исправила namespace субъекта:
```
$ kubectl apply -f broken-fixed/02-rolebinding.yaml
$ kubectl auth can-i list pods --as=system:serviceaccount:demo:reader -n demo
yes
```

**Критерий победы:**
```
$ kubectl get pods -n demo
NAME                         READY   STATUS    RESTARTS   AGE
api-explorer                 1/1     Running   0          3m45s
calc-app-fb9b9c7cf-6c5th     1/1     Running   0          24s
calc-app-fb9b9c7cf-cs9v7     1/1     Running   0          23s
calc-audit-f899c4df5-w4vds   1/1     Running   0          9m36s
tester                       1/1     Running   0          10m
$ curl -s "http://localhost:5000/calc?op=add&a=1&b=1"
{"hostname":"calc-app-fb9b9c7cf-6c5th","result":2.0}
$ curl -s http://localhost:5000/audit-status
{"audit_url":"http://calc-audit:5000/record","detail":"HTTP 200","hostname":"calc-app-fb9b9c7cf-6c5th","last_delivery_ok":true}
$ kubectl exec api-explorer -n demo -- sh -c '...curl .../api/v1/namespaces/demo/pods' | grep -o calc-app | head -1
calc-app
```

Исправленные манифесты - [broken-fixed/](broken-fixed/), поломки помечены
комментариями "ПОЛОМКА".

| # | Что | Где | Как нашла | Как починила |
|---|---|---|---|---|
| 1 | поды калькулятора не создаются: `FailedCreate ... violates PodSecurity "restricted:latest"` (+ нет тома для `/data` при read-only ФС) | `03-deployment-secure.yaml`: нет pod/container `securityContext`, нет `volumes` | `get pods` → подов calc нет; `get rs` → `DESIRED 2 CURRENT 0`; `describe rs` → Events | добавила runAsNonRoot/runAsUser/fsGroup/seccomp, allowPrivilegeEscalation: false, drop ALL, emptyDir в `/data`, automountServiceAccountToken: false |
| 2 | записи в audit не доходят: `last_delivery_ok: false`, `urlopen error timed out` | `01-np-audit.yaml`: `from.podSelector app: calc-app` | `/audit-status` (`timed out` = сеть, не DNS) → `describe networkpolicy` → сравнить с `get pods --show-labels` | `app: calc` |
| 3 | api-explorer получает `Forbidden` на список подов | `02-rolebinding.yaml`: `subjects[].namespace: kube-system` | запрос из api-explorer → 403 → `describe rolebinding` → `get sa -n kube-system reader` → NotFound | `namespace: demo`; проверка `auth can-i` → yes |

1. **Уровни:** поломка 1 - **допуск подов** (Pod Security Admission);
   поломка 2 - **сеть** (NetworkPolicy); поломка 3 - **права API** (RBAC).
2. Сложнее всего было заметить проблему с сетью. Калькулятор выдавал правильный результат, а число записей в аудите не менялось. По одной проверке /health я бы этого не увидела.
3. После обновления я бы каждый раз проверяла весь сценарий. Сначала дождалась бы rollout, потом отправила пример на /calc и сравнила счётчик аудита до и после. Для reader отдельно проверила бы can-i и запрос списка подов.

## Задание 13. Разбор и финальный челлендж

За основу я взяла игру из задания 5. Тогда из её пода ещё можно было обратиться к калькулятору. Для самой игры этот доступ оказался лишним, поэтому в финальной конфигурации я закрыла исходящие соединения и убрала токен.

### Финальный челлендж: «безопасная игровая зона»

Обычный образ игры (`nginx:1.27-alpine`) запускается от root и слушает 80 -
под restricted он не пройдёт. Собрала свой образ на базе
`nginxinc/nginx-unprivileged` - [../game/Dockerfile.unprivileged](../game/Dockerfile.unprivileged)

```
$ docker build -t game-2048:v2 -f ../game/Dockerfile.unprivileged /home/vikuxa/k8s-block5-students/app/game
$ minikube image load game-2048:v2
$ docker run --rm --entrypoint sh game-2048:v2 -c 'id; grep -E "listen|pid" ...'
uid=101(nginx) gid=101(nginx) groups=101(nginx),101(nginx)
/etc/nginx/conf.d/default.conf:    listen       8080;
/etc/nginx/nginx.conf:pid        /tmp/nginx.pid;
```

Манифест - [games-secure.yaml](games-secure.yaml):
- **Namespace** `games` с `pod-security.kubernetes.io/enforce=restricted`
  (и `warn=restricted`);
- **NetworkPolicy** `default-deny-all` - все поды, `policyTypes: [Ingress,
  Egress]` без правил: всё входящее и **всё исходящее, включая DNS**,
  запрещено;
- **NetworkPolicy** `allow-game-http` - к подам `app: game-2048` входящие
  откуда угодно, но только на порт пода **8080**. Снаружи игра по-прежнему
  на **80**: Service `NodePort` `port: 80 → targetPort: 8080` (NetworkPolicy
  смотрит на порт пода, а непривилегированный nginx не может слушать порт
  < 1024);
- **Deployment** `game-2048:v2`: `automountServiceAccountToken: false`,
  `runAsNonRoot`, `runAsUser/Group: 101`, `seccomp RuntimeDefault`,
  `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, `drop ALL`,
  emptyDir в `/tmp` (там pid и временные файлы nginx), readiness-проба и
  ресурсы.

```
$ kubectl apply -f games-secure.yaml
Warning: existing pods in namespace "games" violate the new PodSecurity enforce level "restricted:latest"
Warning: game-2048-9bc866c7f-wkj68: allowPrivilegeEscalation != false, unrestricted capabilities, runAsNonRoot != true, seccompProfile
namespace/games configured
networkpolicy.networking.k8s.io/default-deny-all created
networkpolicy.networking.k8s.io/allow-game-http created
deployment.apps/game-2048 configured
service/game-2048 configured
deployment "game-2048" successfully rolled out

$ kubectl get pods,svc,networkpolicy -n games
pod/game-2048-68bd8bcddb-srd9r   1/1     Running       0          1s
pod/game-2048-9bc866c7f-wkj68    1/1     Terminating   0          8m23s      ← старый рутовый под уходит
service/game-2048   NodePort   10.105.239.22   <none>        80:32240/TCP   8m23s
networkpolicy.networking.k8s.io/allow-game-http    app=game-2048   1s
networkpolicy.networking.k8s.io/default-deny-all   <none>          1s
$ kubectl get ns games --show-labels
games   Active   kubernetes.io/metadata.name=games,pod-security.kubernetes.io/enforce=restricted,pod-security.kubernetes.io/warn=restricted
```

**Проверка челленджа:**
```
# 1. игра открывается (туннель minikube service game-2048 -n games)
$ curl -s http://127.0.0.1:45041/ | grep -i "<title>"
  <title>2048</title>
$ curl -s -o /dev/null -w "js: %{http_code}\n" http://127.0.0.1:45041/js/game_manager.js
js: 200

# 2. audit из игры недоступен
$ kubectl exec -n games deploy/game-2048 -- wget -qO- -T 3 http://calc-audit.demo:5000/count
wget: bad address 'calc-audit.demo:5000'                  ← DNS тоже закрыт
command terminated with exit code 1
$ kubectl exec -n games deploy/game-2048 -- wget -qO- -T 3 http://10.98.244.15:5000/count
wget: download timed out                                   ← и по IP сервиса
$ kubectl exec -n games deploy/game-2048 -- wget -qO- -T 3 http://93.184.215.14/
wget: download timed out                                   ← и в интернет

# 3. токена нет
$ kubectl exec -n games deploy/game-2048 -- ls /var/run/secrets/kubernetes.io/serviceaccount
ls: /var/run/secrets/kubernetes.io/serviceaccount: No such file or directory
command terminated with exit code 1
```
Дополнительно:
```
$ kubectl exec -n games deploy/game-2048 -- sh -c 'id; touch /etc/x; grep -E "^CapEff|NoNewPrivs|Seccomp:" /proc/1/status'
uid=101(nginx) gid=101(nginx) groups=101(nginx)
touch: /etc/x: Read-only file system
CapEff:	0000000000000000
NoNewPrivs:	1
Seccomp:	2

$ kubectl exec tester -n demo -- curl -s -m 3 -o /dev/null -w "%{http_code}" http://game-2048.games/
200                                                         ← публичная игра доступна и изнутри

$ kubectl run root-try -n games --image=curlimages/curl:8.10.1 --restart=Never -- sleep 10
Error from server (Forbidden): pods "root-try" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (...), unrestricted capabilities (...), runAsNonRoot != true (...), seccompProfile (...)
```
Сравнение с заданием 5: был root, токен API и выход в интернет и к
внутренним сервисам - стали uid 101, без токена, без исходящих соединений, с
read-only ФС, а namespace не пускает новые небезопасные поды.

## Вывод

Больше всего запомнилась проверка с tester. Сначала могла читать и менять журнал из постороннего пода. После настройки NetworkPolicy запрос перестал проходить, но стоило изменить метку, и доступ вернулся, поэтому важно проверять ещё и то, кто может менять метки.

В последнем задании я отдельно проверила, что игра открывается в браузере и что из её пода нельзя обратиться к внутренним сервисам. Одной проверки страницы для этого было бы мало.

---

**Файлы:**
[audit-deployment.yaml](audit-deployment.yaml) ·
[audit-service.yaml](audit-service.yaml) ·
[deployment-v5.yaml](deployment-v5.yaml) ·
[service.yaml](service.yaml) ·
[tester-pod.yaml](tester-pod.yaml) ·
[np-default-deny.yaml](np-default-deny.yaml) ·
[np-allow-calc.yaml](np-allow-calc.yaml) ·
[np-allow-audit.yaml](np-allow-audit.yaml) ·
[game-namespace.yaml](game-namespace.yaml) ·
[game-deployment.yaml](game-deployment.yaml) ·
[game-service.yaml](game-service.yaml) ·
[np-egress-calc.yaml](np-egress-calc.yaml) ·
[sa.yaml](sa.yaml) ·
[role.yaml](role.yaml) ·
[rolebinding.yaml](rolebinding.yaml) ·
[api-explorer.yaml](api-explorer.yaml) ·
[deployment-secure.yaml](deployment-secure.yaml) ·
[broken-fixed/](broken-fixed/) ·
[games-secure.yaml](games-secure.yaml) ·
[../game/Dockerfile.unprivileged](../game/Dockerfile.unprivileged)
