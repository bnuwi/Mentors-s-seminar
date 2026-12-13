# Лабораторная работа № 6. Helm и Kustomize

**Мельникова Виктория, МИНДА251**  

## Задание 0. Подготовка

```text
NAME       STATUS   ROLES           AGE    VERSION
minikube   Ready    control-plane   6d1h   v1.37.0
v3.17.3+ge4da497
docker.io/library/game-hextris:v1
docker.io/library/game-floppy:v1
docker.io/library/game-2048:v2
docker.io/library/game-2048:v1
```

## Задание 1. Два окружения вручную

В [raw](raw/) у меня получилось четыре файла. Для prod поменяла namespace в обоих манифестах, в Deployment ещё указала три реплики и APP_ENV=prod. Вот что вернул /version в каждом окружении.

```text
{"env":"dev","hostname":"calc-app-8445b46475-gkqgh","version":"6.0"}
{"env":"prod","hostname":"calc-app-5dd454b945-vxbg4","version":"6.0"}
```

Даже для двух небольших изменений пришлось следить за четырьмя местами. В каждом Deployment я указала DATA_DIR=/data и назвала порт http. Для пяти окружений это уже получается десять правок. Если одну пропустить, получится дрейф конфигураций. Я бы оставила порт, образ и пробы в общем шаблоне, а окружение и число реплик вынесла в отдельные файлы. После проверки удалила ресурсы из raw.

## Задание 2. Первый чарт

```bash
helm install calc-dev calc-chart -n demo-dev
helm list -n demo-dev
```

```text
NAME    	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART     	APP VERSION
calc-dev	demo-dev 	1       	2026-12-12 17:01:18.139131666 +0300 MSK	deployed	calc-0.1.0	6.0
{"env":"dev","hostname":"calc-dev-calc-7dcc897579-bvn24","version":"6.0"}
```

У [чарта калькулятора](calc-chart/) имя calc. Шаблон calc.fullname добавляет к нему имя релиза. Поэтому второй экземпляр calc2-dev получит Service calc2-dev-calc и свой Deployment. В селектор тоже входит имя релиза.

В values явно оставила тег v6. При пустом теге Helm подставляет appVersion. Это удобно, когда версии совпадают, но образ calc-app:6.0 я не собирала. В Kubernetes создаются ресурсы из готовых YAML. Файл _helpers.tpl нужен для подстановок, своего объекта у него нет. Сам Helm хранит данные релиза в Secret.

### Разминка 1. helm create

Посмотрела, что сгенерировал helm create demo-chart. Для калькулятора оставила бы Chart.yaml, values.yaml, Deployment, Service, общие функции и проверку доступности. Ingress и HPA пока не нужны. Удобно открыть готовый пример и посмотреть, как связаны метки, пробы и порты.

## Задание 3. Настройки dev и prod

```bash
helm install calc-prod calc-chart -n demo-prod -f calc-chart/values-prod.yaml
helm upgrade calc-dev calc-chart -n demo-dev -f calc-chart/values-dev.yaml --set replicaCount=2
helm list -A
```

```text
NAME       	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART             	APP VERSION
calc-dev   	demo-dev 	2       	2026-12-12 17:01:20.548739721 +0300 MSK	deployed	calc-0.1.0        	6.0
calc-prod  	demo-prod	1       	2026-12-12 17:01:20.172904005 +0300 MSK	deployed	calc-0.1.0        	6.0
floppy-prod	games    	1       	2026-12-12 16:59:48.383686561 +0300 MSK	deployed	floppy-0.1.0      	1.0
floppy-test	games    	1       	2026-12-12 16:59:48.058917138 +0300 MSK	deployed	floppy-0.1.0      	1.0
hextris    	games    	1       	2026-12-12 16:59:47.724723656 +0300 MSK	deployed	browser-game-0.1.0	1.0
lab6-2048  	games    	1       	2026-12-12 16:59:47.39627227 +0300 MSK 	deployed	browser-game-0.1.0	1.0
{"env":"prod","hostname":"calc-prod-calc-85f9c8ffd8-mb5k6","version":"6.0"}
persistentvolumeclaim/calc-prod-calc   Bound    pvc-f7721eb9-4a2a-4744-b606-8f7439948c26   100Mi      RWO            standard       <unset>                 2s
```

В dev по умолчанию одна реплика и emptyDir. Разово я подняла число реплик до двух через --set. Для постоянных настроек удобнее -f, потому что в Git видно, когда и зачем менялся файл. Общие значения оставила в values.yaml, а отличия в [dev](calc-chart/values-dev.yaml) и [prod](calc-chart/values-prod.yaml).

Чтобы проверить удаление PVC, установила отдельный релиз pvc-check без подов. До uninstall заявка была Bound, после удаления список PVC в demo-dev оказался пустым. Здесь PVC входит в состав чарта. Что дальше будет с томом, зависит от reclaimPolicy. Рабочую заявку prod не удаляла.

## Задание 4. Подстановки в шаблонах

Сравнила вывод helm template с разными параметрами.

| Что проверяла | Без переопределения | С изменением |
|---|---|---|
| replicaCount | replicas: 1 | --set replicaCount=5 даёт replicas: 5 |
| image.tag | calc-app:v6 | пустая строка даёт calc-app:6.0 |
| kind: PersistentVolumeClaim | в dev 0 | в prod 1 |

Для demo-release получилось имя demo-release-calc. Через include один и тот же набор меток попадает в matchLabels и в шаблон пода. Если шаблон пода не подходит под селектор, API отклонит Deployment. Минус в начале выражения убирает пробелы и переносы слева. Если убрать нужный перенос, две строки YAML могут склеиться.

### Разминка 2. Отступы

Убрала nindent 4 и минус у include в копии Service. Получилось так.

```text
  selector:
    app.kubernetes.io/name: calc
app.kubernetes.io/instance: calc-dev
  ports:
```

Вторая метка вышла из selector. Пробелы перед выражением влияют только на первую строку. Helm вставляет текст, поэтому для всего блока явно добавила перенос и четыре пробела через nindent 4.

## Задание 5. Обновление и откат

Перед обновлением отправила на /calc пример 5 + 6. Затем поменяла appVersion с 6.0 на 6.1 и выполнила upgrade. В ConfigMap уже была новая версия, но /version по-прежнему возвращал 6.0. Переменные из envFrom читаются при запуске контейнера. Помог kubectl rollout restart deploy/calc-prod-calc -n demo-prod.

Подставила несуществующий тег v9.9. С политикой Never новый под получил ErrImageNeverPull. При RollingUpdate старые поды продолжали обслуживать запросы, пока новая реплика не была готова. Вот история до отката, ответ после helm rollback calc-prod 2 -n demo-prod и итоговая история.

```text
{"env":"prod","hostname":"calc-prod-calc-85f9c8ffd8-jkqg7","version":"6.0"}
{"env":"prod","hostname":"calc-prod-calc-7d4f95bfd9-6ccsw","version":"6.1"}
calc-prod-calc-7bd4fdd889-8r6wn   0/1     ErrImageNeverPull   0          3s
REVISION	UPDATED                 	STATUS    	CHART     	APP VERSION	DESCRIPTION
1       	Sat Dec 12 17:01:20 2026	superseded	calc-0.1.0	6.0        	Install complete
2       	Sat Dec 12 17:01:25 2026	superseded	calc-0.1.0	6.1        	Upgrade complete
3       	Sat Dec 12 17:01:30 2026	deployed  	calc-0.1.0	6.1        	Upgrade complete
{"env":"prod","hostname":"calc-prod-calc-7d4f95bfd9-b6b2f","version":"6.1"}
{"count":1,"last":["2026-12-12T14:01:25 calc-prod-calc-85f9c8ffd8-jkqg7 add 5.0 6.0 = 11.0"]}
REVISION	UPDATED                 	STATUS    	CHART     	APP VERSION	DESCRIPTION
1       	Sat Dec 12 17:01:20 2026	superseded	calc-0.1.0	6.0        	Install complete
2       	Sat Dec 12 17:01:25 2026	superseded	calc-0.1.0	6.1        	Upgrade complete
3       	Sat Dec 12 17:01:30 2026	superseded	calc-0.1.0	6.1        	Upgrade complete
4       	Sat Dec 12 17:01:34 2026	deployed  	calc-0.1.0	6.1        	Rollback to 2
```

В четвёртой ревизии снова получила 6.1. В /history остался мой пример. Helm вернул манифесты второй ревизии. Возвращать вместе с ними старое содержимое диска было бы опасно, ведь тогда пропали бы более свежие вычисления.

## Задание 6. Две игры из одного чарта

В games уже был Service game-2048 из блока 5, поэтому первый релиз назвала lab6-2048. Ограничения restricted и default-deny сохранила. В [чарте](game-chart/) nginx запускается с UID 101 на порту 8080. [Сетевое правило](games-ingress.yaml) разрешает входящие подключения к этому порту у новых игр.

```bash
kubectl apply -f games-ingress.yaml
helm install lab6-2048 game-chart -n games
helm install hextris game-chart -n games -f game-chart/values-hextris.yaml
```

![2048 после нескольких ходов](2048.png)

![Страница Hextris](hextris.png)

К моменту проверки я уже установила оба релиза Floppy Bird. Сравнила helm list -n games до и после helm uninstall hextris -n games.

```text
NAME       	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART             	APP VERSION
floppy-prod	games    	1       	2026-12-12 16:59:48.383686561 +0300 MSK	deployed	floppy-0.1.0      	1.0
floppy-test	games    	1       	2026-12-12 16:59:48.058917138 +0300 MSK	deployed	floppy-0.1.0      	1.0
hextris    	games    	1       	2026-12-12 16:59:47.724723656 +0300 MSK	deployed	browser-game-0.1.0	1.0
lab6-2048  	games    	1       	2026-12-12 16:59:47.39627227 +0300 MSK 	deployed	browser-game-0.1.0	1.0

$ helm uninstall hextris -n games
release "hextris" uninstalled
NAME       	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART             	APP VERSION
floppy-prod	games    	1       	2026-12-12 16:59:48.383686561 +0300 MSK	deployed	floppy-0.1.0      	1.0
floppy-test	games    	1       	2026-12-12 16:59:48.058917138 +0300 MSK	deployed	floppy-0.1.0      	1.0
lab6-2048  	games    	1       	2026-12-12 16:59:47.39627227 +0300 MSK 	deployed	browser-game-0.1.0	1.0
```

Здесь для имени хватает .Release.Name. У калькулятора дополнительно подставляется имя чарта, что удобно, если в релизе несколько компонентов. Вместо ручного выбора портов как в docker run -p у каждой игры свой Service и автоматически выделенный NodePort. В браузере я открывала сервисы через port-forward.

### Разминка 3. Два способа отката

Дважды указала для lab6-2048 тег missing. После helm rollback в истории появилась ревизия 3 с Rollback to 1. Во второй раз kubectl rollout undo восстановил под, а в helm history последней осталась ревизия 4 с нерабочим тегом. Для срочного возврата шаблона пода достаточно undo. Чтобы привести в порядок весь релиз и его историю, в конце снова сделала откат через Helm.

## Задание 7. Проверка до установки

Сравнила два рендера через diff. Затем поверх prod передала временный файл с replicaCount: три.

```text
<   APP_ENV: "dev"
>   APP_ENV: "prod"
> kind: PersistentVolumeClaim
<   replicas: 1
>   replicas: 3
<           emptyDir: {}
==> Linting calc-chart
[INFO] Chart.yaml: icon is recommended

1 chart(s) linted, 0 chart(s) failed
  replicas: три
```

Меня удивило, что lint прошёл. Слово "три" допустимо в YAML, а в чарте нет схемы с проверкой типа. На этапе server-side dry-run API отклонил такой Deployment. В CI бы запускала lint и template для всех окружений до установки, затем проверяла результат через kubectl apply --dry-run=server. Даже корректный YAML может ссылаться на отсутствующий образ. Diff готовых файлов показывает ещё и результат условий, например появление PVC.

## Задание 8. База Kustomize

В [базе](kustomize/base/) лежат обычные Deployment и Service. Проверила kubectl kustomize kustomize/base и пробное применение с --dry-run=client.

```text
apiVersion: v1
kind: Service
metadata:
  labels:
    app.kubernetes.io/managed-by: kustomize
  name: calc-app
```

Метка появилась сразу на двух объектах. В отдельных YAML я бы добавляла её дважды. В Helm значения подставляются при рендере, а здесь я накладываю изменения на готовые ресурсы. Применять базу через -f рискованно, в ней нет namespace окружения и ещё не создан calc-config, на который ссылается под.

## Задание 9. Оверлеи

Сравнила [dev](kustomize/overlays/dev/) и [prod](kustomize/overlays/prod/), затем применила оба через kubectl apply -k. В prod поменяла APP_ENV с prod на production и вернула обратно.

```text
<   APP_ENV: "dev"
>   APP_ENV: "prod"
<   replicas: 1
>   replicas: 3
<   APP_ENV: dev
>   APP_ENV: prod
<   replicas: 1
>   replicas: 3
-            name: prod-calc-config-t28bd96kb5
+            name: prod-calc-config-6875htfff5
{"env":"prod","hostname":"prod-calc-app-699468c6d5-hjsvz","version":"6.0"}
{"env":"production","hostname":"prod-calc-app-d75999f99-f2fsq","version":"6.0"}
{"env":"prod","hostname":"prod-calc-app-699468c6d5-26lln","version":"6.0"}
```

У новой ConfigMap изменился суффикс. Kustomize подставил новое имя в шаблон пода, и Deployment сам запустил обновление. В задании 5 имя оставалось прежним, поэтому там потребовался ручной restart. Старую ConfigMap я всё ещё видела в списке.

Различия окружений теперь собраны в overlays. В патче видно конкретный объект и поле, а --set меняет входное значение чарта. Для проверки в Git мне проще читать небольшой патч.

### Разминка 4. kubectl diff -k

При пробном изменении числа реплик diff показал в Deployment строки `-  replicas: 3` и `+  replicas: 5`. При смене APP_ENV появились новая ConfigMap и другая ссылка в Deployment. Я бы показывала этот diff в CI перед подтверждением выкладки.

## Задание 10. Сравнение

| Критерий | Helm | Kustomize |
|---|---|---|
| Подход | Шаблоны | База и изменения поверх неё |
| Параметры | values и --set | overlays, patches и генераторы |
| Откат | history и rollback | Применить предыдущую версию из Git |
| Состояние | Обычно Secret на ревизию | Отдельной истории релизов нет |
| Запуск | helm | Встроен в kubectl |
| Условия и циклы | if и range | Нет собственных шаблонных циклов |
| Чужие приложения | Готовые чарты | Можно подключить готовую базу |

1. Для PostgreSQL взяла бы поддерживаемый Helm-чарт и проверила настройки диска.
2. Для своего сервиса в четырёх окружениях выбрала бы одну базу и четыре оверлея. Команде уже знаком YAML.
3. Для rollback нужен Helm. Кто именно запустил обновление, я бы смотрела в журнале CI или аудите Kubernetes.
4. На час подняла бы replicas до пяти через --set для Helm или временным патчем для Kustomize. После нагрузки вернула бы три.

## Задание 11. Что сломалось

| Симптом | Где нашла причину | Что исправила |
|---|---|---|
| unexpected "}" in operand | [Deployment](broken/calc-chart/templates/deployment.yaml), строка 21 | Закрыла выражение с default второй фигурной скобкой. Ошибка видна уже в helm template. |
| ErrImageNeverPull | [values-prod.yaml](broken/calc-chart/values-prod.yaml) | Вместо отсутствующего v6.1-dev указала v6. До установки можно сверить тег из рендера со списком minikube image ls. |
| accumulation err | [kustomization.yaml](broken/kustomize-prod/kustomization.yaml) | Путь ../base вёл в broken/base. Указала ../../kustomize/base и проверила kubectl kustomize. |

Обычный upgrade вернул успех сразу после применения манифестов. Для ожидания готовности я бы добавила --wait --timeout 2m. После исправлений проверила lint, обновление, rollout, /version и сборку оверлея.

```text
1 chart(s) linted, 0 chart(s) failed
deployment "calc-prod-calc" successfully rolled out
{"env":"prod","hostname":"calc-prod-calc-7d4f95bfd9-b6b2f","version":"6.1"}
OK
```

## Задание 12. Floppy Bird

Взяла [исходники nebez/floppybird](https://github.com/nebez/floppybird/tree/efd2c7f740299688e524e57bfa3f635c9b857f82). Через [Dockerfile](../game/Dockerfile) скопировала статику в nginx. Для [floppy-chart](floppy-chart/) четыре файла с нуля. В values оставила одну реплику и тег v1. Для prod передала две реплики при установке.

```bash
bash ../game/build.sh
cp ../versions/Chart-1.0.yaml floppy-chart/Chart.yaml
helm install floppy-test floppy-chart -n games
helm install floppy-prod floppy-chart -n games --set replicaCount=2
kubectl -n games port-forward svc/floppy-prod 18483:80
```

![Floppy Bird через сервис floppy-prod](floppy.png)

Начинала с chart 0.1.0 и appVersion 1.0. В [Chart.yaml](floppy-chart/Chart.yaml) оставила обновлённый вариант 0.1.1 с appVersion 1.1. Версия попадает в метку шаблона пода, поэтому при обновлении поды пересоздались. Сам образ игры остался game-floppy:v1.

```bash
cp ../versions/Chart-1.1.yaml floppy-chart/Chart.yaml
helm upgrade floppy-prod floppy-chart -n games --set replicaCount=2 --wait
helm history floppy-prod -n games
helm rollback floppy-prod 1 -n games --wait
helm history floppy-prod -n games
helm list -n games
```

```text
REVISION	UPDATED                 	STATUS    	CHART       	APP VERSION	DESCRIPTION
1       	Sat Dec 12 16:59:48 2026	superseded	floppy-0.1.0	1.0        	Install complete
2       	Sat Dec 12 17:02:30 2026	deployed  	floppy-0.1.1	1.1        	Upgrade complete
Rollback was a success! Happy Helming!
REVISION	UPDATED                 	STATUS    	CHART       	APP VERSION	DESCRIPTION
1       	Sat Dec 12 16:59:48 2026	superseded	floppy-0.1.0	1.0        	Install complete
2       	Sat Dec 12 17:02:30 2026	superseded	floppy-0.1.1	1.1        	Upgrade complete
3       	Sat Dec 12 17:02:32 2026	deployed  	floppy-0.1.0	1.0        	Rollback to 1
NAME       	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART             	APP VERSION
floppy-prod	games    	3       	2026-12-12 17:02:32.451254282 +0300 MSK	deployed	floppy-0.1.0      	1.0
floppy-test	games    	1       	2026-12-12 16:59:48.058917138 +0300 MSK	deployed	floppy-0.1.0      	1.0
lab6-2048  	games    	5       	2026-12-12 17:02:29.045580278 +0300 MSK	deployed	browser-game-0.1.0	1.0
NAME                             READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/floppy-prod      2/2     2            2           2m46s
deployment.apps/floppy-test      1/1     1            1           2m46s
deployment.apps/game-2048        1/1     1            1           5d22h
deployment.apps/lab6-2048        1/1     1            1           2m47s
deployment.apps/overlay-floppy   2/2     2            2           5s

NAME                     TYPE       CLUSTER-IP       EXTERNAL-IP   PORT(S)        AGE
```

### Задание со звёздочкой

Для [Kustomize](floppy-kustomize/) сохранила результат helm template версии 1.0 как обычный YAML. В базе два файла, потому что Deployment и Service лежат в одном game.yaml. В [оверлее](floppy-kustomize/overlays/prod/kustomization.yaml) ещё один файл. Итого три файла против четырёх у Helm. Если разнести ресурсы по разным файлам, получится поровну.

После kubectl apply -k floppy-kustomize/overlays/prod у overlay-floppy поднялись две реплики. Проверила все три сервиса, каждый вернул страницу с заголовком Floppy Bird. В helm list видно только релизы, которые устанавливала через Helm.

## Вывод

На калькуляторе было проще разобраться с обновлением ConfigMap через Kustomize. Изменение имени сразу видно в diff. Для игр как по мне удобнее оказался Helm, можно удалить Hextris одной командой, а потом откатить только floppy-prod и проверить историю отдельно от тестового релиза.

Полные результаты проверок лежат в файлах [калькулятор](../logs/calc.txt), [игры до удаления](../logs/games.txt), [проверки и инцидент](../logs/checks.txt) и [игры и откаты](../logs/final.txt).
