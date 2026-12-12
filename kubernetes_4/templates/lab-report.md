# Отчёт по лабораторной работе № 4
## «Kubernetes. Хранение данных»

**Студент:** Мельникова Виктория
**Группа:** МИНДА251
**Дата:** 06.12.2026

Окружение: WSL2, minikube (docker-драйвер, один узел), Kubernetes `v1.37.0`.
Заполненные манифесты лежат рядом с отчётом, в этой папке.

---

## Задание 0. Проверка окружения

```
$ kubectl get nodes
NAME       STATUS   ROLES           AGE    VERSION
minikube   Ready    control-plane   140m   v1.37.0

$ docker build -t calc-app:v4 app/ && minikube image load calc-app:v4
$ kubectl create namespace demo
namespace/demo created

$ minikube image ls | grep calc-app
docker.io/library/calc-app:v4
docker.io/library/calc-app:v3
docker.io/library/calc-app:v2
docker.io/library/calc-app:v1

$ kubectl get sc
NAME                 PROVISIONER                RECLAIMPOLICY   VOLUMEBINDINGMODE   ALLOWVOLUMEEXPANSION   AGE
standard (default)   k8s.io/minikube-hostpath   Delete          Immediate           false                  140m
```
Перед началом удалила namespace `demo` с финальным стеком блока 3 (он
воспроизводится из `kubernetes_3/templates/final.yaml`). Каталогов `/mnt/data` и
`/mnt/pv-data` на узле ещё не было - начинала с чистого хранилища.

## Задание 1. Деплой без тома

Манифест - [deployment-v4.yaml](deployment-v4.yaml) (namespace `demo`,
`calc-app:v4`, порт 5000, без томов).

До удаления пода:
```
$ curl "http://localhost:5000/calc?op=add&a=2&b=2"
{"hostname":"calc-app-7bc47576cd-crbb9","result":4.0}
$ curl "http://localhost:5000/calc?op=mul&a=6&b=7"
{"hostname":"calc-app-7bc47576cd-crbb9","result":42.0}
$ curl "http://localhost:5000/calc?op=div&a=10&b=4"
{"hostname":"calc-app-7bc47576cd-crbb9","result":2.5}
$ curl http://localhost:5000/stats
{"count":3,"data_dir":"/data","file_exists":true,"history_file":"/data/history.log","hostname":"calc-app-7bc47576cd-crbb9"}

$ kubectl exec deployment/calc-app -n demo -- df -h /data
overlay        1007G   69G  887G   8% /
```

После `kubectl delete pod`:
```
$ curl http://localhost:5000/stats
{"count":0,"data_dir":"/data","file_exists":false,"history_file":"/data/history.log","hostname":"calc-app-7bc47576cd-dm825"}
$ curl http://localhost:5000/history
{"count":0,"last":[]}
```
`count` 3 → 0, hostname другой (`crbb9` → `dm825`).

рестарт контейнера без удаления пода:
```
$ curl "http://localhost:5000/calc?op=add&a=1&b=1"
$ curl http://localhost:5000/stats
{"count":1,...,"hostname":"calc-app-7bc47576cd-dm825"}
$ curl http://localhost:5000/crash
$ curl http://localhost:5000/stats            # после рестарта
{"count":0,"data_dir":"/data","file_exists":false,...,"hostname":"calc-app-7bc47576cd-dm825"}
$ kubectl get pods -n demo
calc-app-7bc47576cd-dm825   1/1     Running   1 (2s ago)   37s
```
Под тот же, а история всё равно пропала.

1. По выводу `df` видно, что у /data нет отдельного тома. Файл history.log записала в доступный для записи слой контейнера.
2. При удалении пода и при обновлении Deployment запускаются новые контейнеры. В образе моей истории нет, поэтому счётчик снова начинается с нуля.
3. После /crash имя пода осталось прежним, изменился только счётчик рестартов. История всё равно пропала, потому что kubelet заново создал контейнер. Дальше я повторила эту проверку с томом.

## Задание 2. emptyDir

Манифест - [deployment-emptydir.yaml](deployment-emptydir.yaml) (том `data`,
`emptyDir: {}`, смонтирован в `/data`).

**Проверка 1 - рестарт контейнера:**
```
$ curl "http://localhost:5000/calc?op=add&a=1&b=1"
{"hostname":"calc-app-54574c669-v5sn5","result":2.0}
$ curl http://localhost:5000/stats
{"count":1,...,"hostname":"calc-app-54574c669-v5sn5"}
$ kubectl exec deployment/calc-app -n demo -- df -h /data
/dev/sdf       1007G   69G  887G   8% /data              ← уже не overlay, а том
$ curl http://localhost:5000/crash
$ curl http://localhost:5000/stats
{"count":1,"data_dir":"/data","file_exists":true,...,"hostname":"calc-app-54574c669-v5sn5"}
$ kubectl get pods -n demo
NAME                       READY   STATUS    RESTARTS     AGE
calc-app-54574c669-v5sn5   1/1     Running   1 (1s ago)   36s
```
count 1 → **1**, имя пода то же, RESTARTS 1.

**Проверка 2 - удаление пода:**
```
$ kubectl delete pod -l app=calc-app -n demo
$ curl http://localhost:5000/stats
{"count":0,"data_dir":"/data","file_exists":false,...,"hostname":"calc-app-54574c669-kbxgx"}
```
count 1 → **0**, под новый.

Где emptyDir физически лежит - каталог на узле внутри каталога пода:
```
$ minikube ssh -- sudo cat /var/lib/kubelet/pods/39963e6c-9ff1-4289-a080-809537c8a187/volumes/kubernetes.io~empty-dir/data/history.log
2026-12-06T14:51:20 calc-app-54574c669-kbxgx sub 5.0 2.0 = 3.0
```
(`39963e6c-…` - UID пода.)

1. Для emptyDir важен UID пода. После /crash контейнер снова получил тот же каталог. Когда я удалила под, у его замены уже был другой UID и пустой каталог.
2. **Для каких данных emptyDir - правильный выбор?**
   - временные файлы и кэш, которые можно пересчитать: распаковка архива,
     промежуточные файлы обработки, кэш картинок/шаблонов, буфер сортировки
     большого набора данных на диске;
   - обмен файлами между контейнерами **одного пода**: init-контейнер скачивает
     конфиг/модель → основной контейнер читает; sidecar собирает логи, которые
     пишет приложение;
   - `emptyDir: {medium: Memory}` - tmpfs для быстрых временных данных
     (учитывается в лимите памяти).
3. При rolling update новые поды получают свои emptyDir. Когда старые поды завершатся, их файлы пропадут.

## Задание 3. hostPath

Манифест - [deployment-hostpath.yaml](deployment-hostpath.yaml)
(`hostPath: /mnt/data`, `type: DirectoryOrCreate`).

```
$ curl "http://localhost:5000/calc?op=mul&a=3&b=3"
{"hostname":"calc-app-78554f9865-z7qnj","result":9.0}
$ curl http://localhost:5000/stats
{"count":1,...,"hostname":"calc-app-78554f9865-z7qnj"}

$ kubectl delete pod -l app=calc-app -n demo
$ curl http://localhost:5000/stats
{"count":1,"data_dir":"/data","file_exists":true,"history_file":"/data/history.log","hostname":"calc-app-78554f9865-v68qd"}
$ curl http://localhost:5000/history
{"count":1,"last":["2026-12-06T14:52:02 calc-app-78554f9865-z7qnj mul 3.0 3.0 = 9.0"]}
```
Под новый (`v68qd`), а в истории запись, сделанная старым подом (`z7qnj`).

```
$ minikube ssh -- sudo cat /mnt/data/history.log
2026-12-06T14:52:02 calc-app-78554f9865-z7qnj mul 3.0 3.0 = 9.0
$ minikube ssh -- sudo ls -la /mnt/data
-rw-r--r-- 1 root root   64 Dec  6 14:52 history.log
```

1. В этот раз файл остался в /mnt/data на узле minikube. Новый под подключил тот же каталог, поэтому в истории я увидела имя предыдущего пода.
2. На другом узле путь выглядел бы так же, но содержимое могло бы отличаться. Если каталога там ещё нет, DirectoryOrCreate создаст пустой. Получилось бы две разные истории.
3. **Почему hostPath небезопасен и когда уместен?**
   - под получает доступ к файловой системе узла: смонтировав `/`,
     `/var/run/containerd/containerd.sock`, `/etc` или `/var/lib/kubelet`,
     можно читать секреты других подов, запускать контейнеры в обход
     Kubernetes, получить root на узле (поэтому Pod Security Standards
     `baseline/restricted` hostPath запрещают);
   - нет изоляции между подами разных команд на одном узле, нет квот на место -
     под может заполнить диск узла;
   - данные не переносимы между узлами и не резервируются.

   Уместен для системных агентов, которым нужен именно узел, обычно в
   DaemonSet: сборщики логов (`/var/log`), node-exporter (`/proc`, `/sys`),
   CSI-драйверы и CNI-плагины, `kube-proxy`; а также для учебных однонодовых
   кластеров вроде minikube (на нём и работает provisioner `standard`).

## Задание 4. PV + PVC

Манифесты - [pv.yaml](pv.yaml) (`calc-pv`, 1Gi, RWO, Retain,
`hostPath: /mnt/pv-data`), [pvc.yaml](pvc.yaml) (`data-pvc`, 1Gi, RWO),
[deployment-pvc.yaml](deployment-pvc.yaml) (`claimName: data-pvc`).

**Ловушка с классом по умолчанию.** Первый вариант PVC (как в шаблоне, без
`storageClassName`) привязался не к нашему PV:
```
$ kubectl apply -f pvc.yaml --dry-run=server -o jsonpath='{.spec.storageClassName}'
standard
$ kubectl apply -f pvc.yaml
$ kubectl get pv,pvc -n demo
NAME                                                        CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS      CLAIM           STORAGECLASS
persistentvolume/calc-pv                                    1Gi        RWO            Retain           Available                   
persistentvolume/pvc-38bfa949-220d-4d87-ac66-de0c643e7ddc   1Gi        RWO            Delete           Bound       demo/data-pvc   standard

NAME                             STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-pvc   Bound    pvc-38bfa949-220d-4d87-ac66-de0c643e7ddc   1Gi        RWO            standard

$ kubectl describe pvc data-pvc -n demo
  Normal  Provisioning           External provisioner is provisioning volume for claim "demo/data-pvc"
  Normal  ProvisioningSucceeded  Successfully provisioned volume pvc-38bfa949-...
```
Admission-плагин `DefaultStorageClass` подставил в PVC `storageClassName:
standard`. PVC привязывается только к PV **того же класса**, а у `calc-pv`
класса нет. Подходящего PV в классе `standard` не нашлось, и provisioner
создал новый динамический PV. Внешне всё `Bound`, но данные легли бы совсем
не туда, куда задумал "администратор". Исправила PVC явной строкой
`storageClassName: ""`. Поле неизменяемое, поэтому PVC пересоздала 
(динамический PV удалился сам - у него `Delete`):
```
$ kubectl get pv,pvc -n demo
NAME                       CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM           STORAGECLASS
persistentvolume/calc-pv   1Gi        RWO            Retain           Bound    demo/data-pvc

NAME                             STATUS   VOLUME    CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-pvc   Bound    calc-pv   1Gi        RWO
```

Монтирование в Deployment:
```
$ curl "http://localhost:5000/calc?op=sub&a=10&b=3"
{"hostname":"calc-app-669968f945-hb6mn","result":7.0}
$ curl http://localhost:5000/stats
{"count":1,...,"hostname":"calc-app-669968f945-hb6mn"}
$ minikube ssh -- sudo cat /mnt/pv-data/history.log
2026-12-06T14:53:49 calc-app-669968f945-hb6mn sub 10.0 3.0 = 7.0
```

1. **Кто «железо», а кто «заявка»?** **PV** описывает реальное хранилище, кластерный объект
   без namespace, создаёт администратор или provisioner. **PVC** - заявка
   приложения, живёт в namespace, создаёт разработчик.
2. **По каким критериям связал PVC с этим PV?** Совпадение
   `storageClassName` (у обоих пустой - см. ловушку выше), `accessModes` PV
   включают запрошенные (RWO), `capacity` PV >= `requests.storage` (1Gi >= 1Gi;
   из подходящих выбирается наименьший), совпадение `volumeMode`
   (Filesystem), PV в статусе `Available`, а также `selector`/`volumeName`,
   если они заданы. **Если просить 10 ГиБ** - подходящего PV нет, PVC висит в
   `Pending`. Проверила отдельной заявкой `big-pvc`:
   ```
   NAME      STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS
   big-pvc   Pending
     Normal  FailedBinding  persistentvolume-controller  no persistent volumes available for this claim and no storage class is set
   ```
   Без `storageClassName: ""` эту заявку тоже удовлетворил бы provisioner
   новым PV на 10 ГиБ.
3. **Зачем два объекта?** Разделение ответственности и уровней:
   - PV - кластерный, PVC и под - в namespace; поды из разных namespace не
     должны ссылаться на "железо" напрямую, а заявка в своём namespace
     подчиняется квотам (`ResourceQuota` на `requests.storage`) и RBAC;
   - разработчик описывает что ему нужно (размер, режим, класс), не зная
     как устроено хранилище (NFS, облачный диск, hostPath) - манифест
     приложения переносим между кластерами;
   - администратор (или provisioner) управляет дисками, их политикой и
     жизненным циклом независимо от подов; PVC держит связь с конкретным PV,
     и данные переживают удаление пода и Deployment.

## Задание 5. Reclaim policy

```
$ kubectl delete deployment calc-app -n demo
$ kubectl delete pvc data-pvc -n demo
$ kubectl get pv
NAME      CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS     CLAIM           STORAGECLASS
calc-pv   1Gi        RWO            Retain           Released   demo/data-pvc
$ kubectl get pvc -n demo
No resources found in demo namespace.

$ minikube ssh -- sudo cat /mnt/pv-data/history.log
2026-12-06T14:53:49 calc-app-669968f945-hb6mn sub 10.0 3.0 = 7.0
```
PVC удалён, PV остался в статусе `Released`, данные на месте.

Повторная заявка:
```
$ kubectl apply -f pvc.yaml
$ kubectl get pvc -n demo
NAME       STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS
data-pvc   Pending
  Normal  FailedBinding  persistentvolume-controller  no persistent volumes available for this claim and no storage class is set

$ kubectl get pv calc-pv -o jsonpath='{.spec.claimRef}'
{"apiVersion":"v1","kind":"PersistentVolumeClaim","name":"data-pvc","namespace":"demo","resourceVersion":"19149","uid":"89eb6636-f2f8-4be7-9187-61361983dd6f"}
```

1. **Почему Released-PV не привязывается?** В PV остался `spec.claimRef` на
   **старую** заявку - с её UID (колонка CLAIM = `demo/data-pvc`). Новый PVC
   с тем же именем - другой объект с другим UID, поэтому PV для него "занят".
   `Released` означает: заявки уже нет, но на диске лежат её данные, и
   Kubernetes не отдаст их автоматически другой заявке. Это защита от утечки
   данных: иначе любой, кто создаст PVC с подходящими параметрами (возможно,
   в другом namespace и с другими правами), получил бы чужую базу.
2. **Как вернуть PV в строй?** Администратор должен осознанно решить судьбу
   данных: либо очистить диск, либо оставить их новому владельцу, - и убрать
   из PV ссылку на старую заявку (`kubectl edit pv calc-pv` - удалить блок
   `claimRef`, или патчем). Сделала так:
   ```
   $ kubectl patch pv calc-pv --type=json -p='[{"op":"remove","path":"/spec/claimRef"}]'
   $ kubectl get pv calc-pv
   calc-pv   1Gi   RWO   Retain   Available
   $ kubectl get pv calc-pv         # через ~15 с
   calc-pv   1Gi   RWO   Retain   Bound    demo/data-pvc
   ```
   PV стал `Available` и привязался к ожидающей заявке. Временный под,
   смонтировавший новый `data-pvc`, прочитал старую историю:
   ```
   2026-12-06T14:53:49 calc-app-669968f945-hb6mn sub 10.0 3.0 = 7.0
   ```
   Можно было и прицельно - указать в новом PVC `volumeName: calc-pv`, а в
   `claimRef` PV - имя и namespace новой заявки без UID.
3. **Policy у динамических PV по умолчанию и почему?** **Delete** - это
   `reclaimPolicy` класса `standard` (видно в `kubectl get sc` и в задании 6).
   Динамический диск создавался под конкретную заявку, никто не заводил
   его руками и не следит за ним; если оставлять такие диски после удаления
   PVC, кластер (и облачный счёт) быстро зарастёт осиротевшими томами. Для
   ценных данных делают свой StorageClass с `reclaimPolicy: Retain` или
   переключают политику у конкретного PV.

## Задание 6. StorageClass

```
$ kubectl describe sc standard
Name:            standard
IsDefaultClass:  Yes
Provisioner:           k8s.io/minikube-hostpath
Parameters:            <none>
AllowVolumeExpansion:  <unset>
ReclaimPolicy:         Delete
VolumeBindingMode:     Immediate
```

Манифест - [pvc-dynamic.yaml](pvc-dynamic.yaml) (`data-dynamic`, RWO, 100Mi,
без `storageClassName`):
```
$ kubectl apply -f pvc-dynamic.yaml
$ kubectl get pvc -n demo
NAME           STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   AGE
data-dynamic   Bound    pvc-a4401bbc-b8cb-4568-b551-deac662c8577   100Mi      RWO            standard       3s
$ kubectl get pv
NAME                                       CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM               STORAGECLASS   AGE
pvc-a4401bbc-b8cb-4568-b551-deac662c8577   100Mi      RWO            Delete           Bound    demo/data-dynamic   standard       3s

$ kubectl get pv -o custom-columns=NAME:.metadata.name,CLAIM:.spec.claimRef.name,POLICY:.spec.persistentVolumeReclaimPolicy,PATH:.spec.hostPath.path
NAME                                       CLAIM          POLICY   PATH
pvc-a4401bbc-b8cb-4568-b551-deac662c8577   data-dynamic   Delete   /tmp/hostpath-provisioner/demo/data-dynamic

$ kubectl describe pvc data-dynamic -n demo
  Normal  ExternalProvisioning   persistentvolume-controller  Waiting for a volume to be created either by the external provisioner 'k8s.io/minikube-hostpath' ...
  Normal  Provisioning           k8s.io/minikube-hostpath_minikube_...  External provisioner is provisioning volume for claim "demo/data-dynamic"
  Normal  ProvisioningSucceeded  k8s.io/minikube-hostpath_minikube_...  Successfully provisioned volume pvc-a4401bbc-...
```

Удаление PVC:
```
$ kubectl delete pvc data-dynamic -n demo
$ kubectl get pv
No resources found
$ minikube ssh -- sudo ls -la /tmp/hostpath-provisioner/demo/     # каталог data-dynamic тоже удалён
total 8
drwxr-xr-x 2 root root 4096 Dec  6 14:55 .
drwxr-xr-x 3 root root 4096 Dec  6 14:52 ..
```

1. **Кто и когда создал PV?** **Provisioner** класса `standard` -
   `k8s.io/minikube-hostpath` (под `storage-provisioner` в `kube-system`) -
   сразу после создания PVC: `volumeBindingMode: Immediate`, поэтому не
   дожидаясь пода, он завёл каталог `/tmp/hostpath-provisioner/demo/data-dynamic`
   на узле и объект PV с `claimRef` на нашу заявку; в событиях PVC это видно
   по шагам `ExternalProvisioning → Provisioning → ProvisioningSucceeded`.
2. **Чем удаление отличается от задания 5?** Там (Retain, статический PV) PVC
   удалился, а PV и данные остались в `Released` и ждали администратора. Здесь
   (Delete) вместе с PVC удалились и PV, и сам каталог с данными. Так
   задумано: динамический том - расходник конкретной заявки, его жизненный
   цикл полностью повторяет жизненный цикл PVC, и автоматическая уборка не
   даёт копиться ничейным дискам. Обратная сторона: случайный
   `kubectl delete pvc` (или удаление namespace) = безвозвратная потеря данных.
3. **`storageClassName: fast-ssd`, которого нет?** PVC навсегда остаётся в
   `Pending` - создать PV некому. Проверила отдельной заявкой:
   ```
   fast-pvc   Pending                                      fast-ssd
     Warning  ProvisioningFailed  persistentvolume-controller  storageclass.storage.k8s.io "fast-ssd" not found
   ```
   Под, который на неё ссылается, тоже будет `Pending` (это и есть поломка 1
   в задании 11). Заявка ожила бы, если бы администратор создал такой класс.

## Задание 7. Access modes

[deployment-pvc.yaml](deployment-pvc.yaml) - `claimName: data-dynamic`,
`replicas: 2`:
```
$ kubectl get pods -n demo -o wide
NAME                        READY   STATUS    RESTARTS   AGE   IP            NODE
calc-app-667df8949f-c8wp6   1/1     Running   0          1s    10.244.0.41   minikube
calc-app-667df8949f-ddh7h   1/1     Running   0          1s    10.244.0.40   minikube
$ kubectl get pvc -n demo
data-dynamic   Bound    pvc-cc47579d-2e67-4808-b7c4-0cfe703892f0   100Mi      RWO            standard
```
Писала в **каждый под отдельно** (port-forward на `pod/...` на два порта):
`kubectl port-forward deployment/...` из инструкции цепляется к одному поду, и
все шесть запросов попали бы в него.
```
{"hostname":"calc-app-667df8949f-c8wp6","result":2.0}
{"hostname":"calc-app-667df8949f-ddh7h","result":5.0}
{"hostname":"calc-app-667df8949f-c8wp6","result":3.0}
{"hostname":"calc-app-667df8949f-ddh7h","result":6.0}
{"hostname":"calc-app-667df8949f-c8wp6","result":4.0}
{"hostname":"calc-app-667df8949f-ddh7h","result":7.0}

$ curl -s http://localhost:5001/history | python3 -m json.tool
{
    "count": 6,
    "last": [
        "2026-12-06T14:55:43 calc-app-667df8949f-c8wp6 add 1.0 1.0 = 2.0",
        "2026-12-06T14:55:43 calc-app-667df8949f-ddh7h add 1.0 4.0 = 5.0",
        "2026-12-06T14:55:43 calc-app-667df8949f-c8wp6 add 1.0 2.0 = 3.0",
        "2026-12-06T14:55:43 calc-app-667df8949f-ddh7h add 1.0 5.0 = 6.0",
        "2026-12-06T14:55:43 calc-app-667df8949f-c8wp6 add 1.0 3.0 = 4.0",
        "2026-12-06T14:55:43 calc-app-667df8949f-ddh7h add 1.0 6.0 = 7.0"
    ]
}
$ curl http://localhost:5002/stats
{"count":6,...,"hostname":"calc-app-667df8949f-ddh7h"}
```
(hostname в истории - второе поле строки, в JSON отдельного ключа `hostname`
нет, поэтому `grep hostname` из инструкции ничего бы не нашёл.) Оба пода видят
один файл на 6 строк, строки от двух разных подов.

Для контраста проверила режим `ReadWriteOncePod` (тот же опыт, 2 реплики):
```
rwop-test-6bd479555d-dfvfs   1/1     Running   0          15s
rwop-test-6bd479555d-vgqgk   0/1     Pending   0          15s
  Warning  FailedScheduling  default-scheduler  0/1 nodes are available: 1 node(s) unavailable due to
           PersistentVolumeClaim with ReadWriteOncePod access mode already in-use by another pod.
```

1. **Почему RWO сработал на двух подах?** "Once" в ReadWriteOnce - это один
   узел, а не один под: том может быть смонтирован на чтение-запись одним
   узлом, и любое число подов на этом узле им пользуется. В minikube узел
   один, оба пода на `minikube` - ограничение не мешает. Если нужно строго
   один под - есть режим `ReadWriteOncePod` (опыт выше).
2. **Когда упадёт с `Multi-Attach`?** Когда том - блочное устройство, которое
   физически подключается к одной машине (AWS EBS, GCE PD, Azure Disk, Ceph
   RBD), а поды попали на разные узлы: диск уже подключён к узлу А, и
   attach-контроллер не может подключить его к узлу Б - второй под висит в
   `ContainerCreating` с событием `Multi-Attach error for volume ... Volume is
   already used by pod(s) ...`. Типичный сценарий - Deployment с RWO-диском при
   rolling update или scale до 2, когда новый под уехал на другой узел.
3. В опыте я увидела все шесть строк. Но RWO не следит за тем, кто и в каком порядке меняет файл. Например, если обе реплики прочитают один счётчик и прибавят по единице, одна запись может затереть другую. Для общей истории я бы использовала базу данных.

## Задание 8. Почему Deployment не подходит для stateful

```
$ kubectl get pods -n demo -o wide
calc-app-667df8949f-c8wp6   1/1     Running   0          59s   10.244.0.41
calc-app-667df8949f-ddh7h   1/1     Running   0          59s   10.244.0.40
$ kubectl delete pod -l app=calc-app -n demo
$ kubectl get pods -n demo -o wide
calc-app-667df8949f-cngpz   1/1     Running   0          24s   10.244.0.43
calc-app-667df8949f-v6cv4   1/1     Running   0          24s   10.244.0.44
```
Суффиксы и IP новые: `c8wp6/ddh7h` → `cngpz/v6cv4`, `.40/.41` → `.43/.44`.

**Шаг 2. Кластер БД:**

1. У обеих реплик изменились имена и IP. Через обычный Service я могу обратиться к приложению, но заранее выбрать конкретную реплику по такому адресу не получится.
2. Если дать трём экземплярам PostgreSQL один каталог данных, второй экземпляр обычно откажется стартовать из-за postmaster.pid. Одновременная запись могла бы испортить базу. Для репликации каждому экземпляру нужен свой каталог.
3. После сбоя Deployment просто восстановит количество подов. 

**Шаг 3. Три свойства, которых не хватает Deployment:**
1. **Стабильная сетевая идентичность** - постоянное имя пода (`calc-0`,
   `calc-1`) и DNS-имя `calc-0.calc-headless...`, которые сохраняются при
   пересоздании.
2. **Стабильное хранилище на под** - у каждого пода свой PVC
   (`volumeClaimTemplates` → `data-calc-N`), который следует за подом с тем
   же номером.
3. **Упорядоченность** - поды создаются, масштабируются и обновляются по
   очереди (0 → 1 → 2, удаление в обратном порядке), и не бывает двух подов
   с одним именем одновременно.

Убрала: `kubectl delete deployment calc-app`, `kubectl delete pvc data-dynamic`.

## Задание 9. StatefulSet

Манифесты - [service-headless.yaml](service-headless.yaml) (`calc-headless`,
`clusterIP: None`, selector `app: calc`) и [statefulset.yaml](statefulset.yaml)
(`calc`, 3 реплики, `serviceName: calc-headless`, `volumeClaimTemplates`
`data` на 100Mi).

```
$ kubectl get svc -n demo
NAME            TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)   AGE
calc-headless   ClusterIP   None         <none>        80/TCP    0s

$ kubectl get pods -n demo -w
calc-0   0/1     Pending             0          0s
calc-0   0/1     ContainerCreating   0          0s
calc-0   1/1     Running             0          1s
calc-1   0/1     Pending             0          0s       ← только после Ready calc-0
calc-1   0/1     ContainerCreating   0          0s
calc-1   1/1     Running             0          0s
calc-2   0/1     Pending             0          0s       ← только после Ready calc-1
calc-2   0/1     ContainerCreating   0          1s
calc-2   1/1     Running             0          1s

$ kubectl get pods,pvc -n demo
NAME         READY   STATUS    RESTARTS   AGE
pod/calc-0   1/1     Running   0          2s
pod/calc-1   1/1     Running   0          1s
pod/calc-2   1/1     Running   0          1s

NAME                                STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-calc-0   Bound    pvc-47d83750-014a-44db-8565-1f6e30ed795a   100Mi      RWO            standard
persistentvolumeclaim/data-calc-1   Bound    pvc-2afcf464-8f97-4f7d-acd7-612fbe9d7d10   100Mi      RWO            standard
persistentvolumeclaim/data-calc-2   Bound    pvc-f249dd4a-bf1d-402a-baf2-9cf37ddd66ed   100Mi      RWO            standard
```
Порядок соблюдён, но всё прошло за пару секунд: проб нет, и под считается
Ready сразу после старта контейнера.

Запись в каждый под:
```
$ curl "http://localhost:5001/calc?op=add&a=100&b=0"     # calc-0
{"hostname":"calc-0","result":100.0}
$ curl "http://localhost:5002/calc?op=add&a=200&b=0"     # calc-2
{"hostname":"calc-2","result":200.0}
$ curl http://localhost:5001/stats
{"count":1,...,"hostname":"calc-0"}
$ curl http://localhost:5002/stats
{"count":1,...,"hostname":"calc-2"}
$ curl http://localhost:5003/stats                       # calc-1, в него не писали
{"count":0,...,"hostname":"calc-1"}
```
hostname пода теперь просто `calc-0` - без случайного суффикса.

1. **Откуда три PVC?** Их создал **контроллер StatefulSet** по
   `volumeClaimTemplates`: перед созданием каждого пода он проверяет, есть ли
   PVC `<шаблон>-<под>`, и если нет - создаёт его из шаблона (с метками пода,
   `app=calc`). Дальше обычное динамическое провижинирование: класс
   `standard` создал под каждый PVC свой PV.
2. **Что в имени PVC связывает его с подом?** Имя строится по правилу
   `<имя volumeClaimTemplate>-<имя StatefulSet>-<порядковый номер>`:
   `data` + `calc` + `1` = `data-calc-1`. Номер (ordinal) пода - ключ связи. В
   спецификации пода это видно явно:
   ```
   $ kubectl get pod calc-1 -n demo -o jsonpath='{.spec.volumes[0]}'
   {"name":"data","persistentVolumeClaim":{"claimName":"data-calc-1"}}
   ```
3. С настройкой OrderedReady сначала запустился calc-0. Только после его готовности появился calc-1, затем calc-2. При уменьшении числа реплик порядок обратный. Это удобно, если остальным экземплярам для запуска нужен первый. Лидера выбирает само приложение, если порядок не важен, можно указать Parallel.

## Задание 10. Стабильная идентичность

**Шаг 1. Удаляю calc-1:**
```
$ kubectl get pods -n demo -o wide
calc-0 10.244.0.45
calc-1 10.244.0.46
calc-2 10.244.0.47
$ kubectl delete pod calc-1 -n demo
$ kubectl get pods -n demo -w
calc-1   1/1     Terminating   0          14s
calc-1   0/1     Error         0          54s
calc-1   0/1     Pending       0          0s
calc-1   0/1     ContainerCreating   0          0s
calc-1   1/1     Running             0          0s
$ kubectl get pods -n demo -o wide
calc-0   56s   10.244.0.45
calc-1   0s    10.244.0.48
calc-2   55s   10.244.0.47
```
Новый под тоже называется calc-1. IP изменился. Пока старый под завершал работу, замена не запускалась. В моём случае ожидание заняло около 40 секунд.

**Шаг 2. DNS:**
```
$ kubectl run -it --rm debug --image=calc-app:v4 ... python -c "..."
calc-0.calc-headless.demo.svc.cluster.local 10.244.0.45
calc-1.calc-headless.demo.svc.cluster.local 10.244.0.48
calc-2.calc-headless.demo.svc.cluster.local 10.244.0.47
calc-headless -> ['10.244.0.45', '10.244.0.47', '10.244.0.48']
```
`calc-1.calc-headless...` уже указывает на новый IP `.48`. Имя самого
headless-сервиса возвращает все IP подов (нет ClusterIP).

**Шаг 3. Данные пересозданного пода:**
```
$ curl "http://localhost:5001/calc?op=add&a=1&b=1"      # calc-1
{"hostname":"calc-1","result":2.0}
$ curl http://localhost:5001/stats
{"count":1,...,"hostname":"calc-1"}

$ kubectl delete pod calc-1 -n demo                     # UID 3b83ce8f-… → a95d6037-…
$ kubectl wait --for=condition=Ready pod/calc-1 -n demo --timeout=60s
pod/calc-1 condition met
$ curl http://localhost:5001/stats
{"count":1,"data_dir":"/data","file_exists":true,"history_file":"/data/history.log","hostname":"calc-1"}
$ curl http://localhost:5001/history
{"count":1,"last":["2026-12-06T14:58:51 calc-1 add 1.0 1.0 = 2.0"]}
```
Под новый (другой UID), имя старое, PVC тот же, данные целы.

**Шаг 4. Удаляю StatefulSet:**
```
$ kubectl delete statefulset calc -n demo
$ kubectl get pods -n demo
No resources found in demo namespace.
$ kubectl get pvc -n demo
NAME          STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
data-calc-0   Bound    pvc-47d83750-014a-44db-8565-1f6e30ed795a   100Mi      RWO            standard
data-calc-1   Bound    pvc-2afcf464-8f97-4f7d-acd7-612fbe9d7d10   100Mi      RWO            standard
data-calc-2   Bound    pvc-f249dd4a-bf1d-402a-baf2-9cf37ddd66ed   100Mi      RWO            standard
$ kubectl get sts calc -n demo -o jsonpath='{.spec.persistentVolumeClaimRetentionPolicy}'   # (до удаления)
{"whenDeleted":"Retain","whenScaled":"Retain"}
```
Для вопроса 2 подняла StatefulSet заново тем же манифестом - каждый под нашёл
свою старую историю:
```
calc-0: {"count":1,"last":["2026-12-06T14:57:55 calc-0 add 100.0 0.0 = 100.0"]}
calc-1: {"count":1,"last":["2026-12-06T14:58:51 calc-1 add 1.0 1.0 = 2.0"]}
calc-2: {"count":1,"last":["2026-12-06T14:57:55 calc-2 add 200.0 0.0 = 200.0"]}
```

1. После удаления StatefulSet я ещё раз посмотрела список PVC. Все три остались, потому что по умолчанию действует Retain. То же самое происходит при уменьшении числа реплик.
2. Из имени шаблона data, имени StatefulSet calc и номера 1 получается data-calc-1. Когда я заново применила манифест, контроллер нашёл существующую заявку с этим именем. Поэтому calc-1 прочитал именно свою историю.
3. Через обычный ClusterIP запрос мог попасть на любую готовую реплику. У headless-сервиса нет общего виртуального IP. По имени calc-0.calc-headless я могу обратиться именно к нулевой реплике, даже если её IP поменялся.

## Задание 11. Инцидент: «данные пропали»

*От задания 10 остались PVC `data-calc-0..2`.
Сначала применила `broken/` прямо поверх них:
```
pod/calc-0   1/1     Running   0          1s
pod/calc-1   1/1     Running   0          1s
persistentvolumeclaim/data-calc-0   Bound    pvc-47d83750-...   100Mi   RWO   standard
```
Поды сразу Running - поломка с классом хранилища замаскирована:
StatefulSet нашёл существующие PVC по имени и не стал создавать новые из
шаблона с `fast-ssd`. Чтобы воспроизвести инцидент как в проде, удалила
StatefulSet, сервис и PVC и выкатила стек в чистый namespace.

**Шаг 1. Симптомы:**
```
$ kubectl get pods -n demo
NAME     READY   STATUS    RESTARTS   AGE
calc-0   0/1     Pending   0          22s
$ kubectl get pvc -n demo
NAME          STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   AGE
data-calc-0   Pending                                      fast-ssd       22s
$ kubectl describe pod -l app=calc-app -n demo | grep -A8 Events
No resources found in demo namespace.                         ← подов с app=calc-app нет вообще
$ kubectl describe pod calc-0 -n demo
  Warning  FailedScheduling  default-scheduler  0/1 nodes are available: pod has unbound immediate PersistentVolumeClaims. not found
$ kubectl describe pvc -n demo
  Warning  ProvisioningFailed  5s (x3 over 23s)  persistentvolume-controller  storageclass.storage.k8s.io "fast-ssd" not found
$ kubectl get sts calc -n demo
NAME   READY   AGE
calc   0/2     23s
$ kubectl get sc
standard (default)   k8s.io/minikube-hostpath   Delete   Immediate   false
```
Необычное: под `Pending`, PVC `Pending` с классом `fast-ssd`, которого нет в
`get sc`; `calc-1` даже не создан (OrderedReady ждёт `calc-0`); команда из
задания по метке `app=calc-app` не находит ни одного пода, хотя StatefulSet
есть - первая подсказка к поломке 2.

**Поломка 1 - заявка (PVC).** `volumeClaimTemplates` у StatefulSet
неизменяемы - `apply` исправленного файла отклонён:
```
The StatefulSet "calc" is invalid: spec.volumeClaimTemplates: ... field is immutable
```
Поэтому: удалить StatefulSet, удалить зависший PVC `data-calc-0`, применить
заново с `storageClassName: standard`:
```
pod/calc-0   1/1     Running   0          1s
pod/calc-1   1/1     Running   0          0s
persistentvolumeclaim/data-calc-0   Bound    pvc-8d95091b-...   100Mi   RWO   standard
persistentvolumeclaim/data-calc-1   Bound    pvc-23155dc5-...   100Mi   RWO   standard
```

**Поломка 2 - объект (Service).** Поды запустились, но сервис их не видит:
```
$ kubectl get endpoints calc-headless -n demo
NAME            ENDPOINTS   AGE
calc-headless   <none>      32s
$ kubectl get svc calc-headless -n demo -o wide
NAME            TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)   AGE   SELECTOR
calc-headless   ClusterIP   None         <none>        80/TCP    32s   app=calc-app
$ kubectl get pods -n demo --show-labels
calc-0   1/1     Running   ...   app=calc,apps.kubernetes.io/pod-index=0,...
calc-1   1/1     Running   ...   app=calc,apps.kubernetes.io/pod-index=1,...

$ python -c "socket.gethostbyname_ex(...)"     # из пода в кластере
calc-0.calc-headless.demo.svc.cluster.local ERROR [Errno -2] Name or service not known
calc-headless.demo.svc.cluster.local ERROR [Errno -2] Name or service not known
```
Без endpoints у headless-сервиса нет и DNS-записей подов - стабильные имена
из задания 10 не работают. После `selector: app: calc`:
```
calc-headless   10.244.0.59:5000,10.244.0.60:5000   44s
calc-0.calc-headless.demo.svc.cluster.local 10.244.0.59
calc-1.calc-headless.demo.svc.cluster.local 10.244.0.60
```

**Поломка 3 - монтирование.** Всё Running/Bound, но история не сохраняется:
```
$ curl "http://localhost:5000/calc?op=add&a=5&b=5"        # calc-0
{"hostname":"calc-0","result":10.0}
$ curl http://localhost:5000/stats
{"count":1,"data_dir":"/data","file_exists":true,"history_file":"/data/history.log","hostname":"calc-0"}
$ kubectl exec calc-0 -n demo -- sh -c 'echo DATA_DIR=$DATA_DIR; df -h /data /var/data; ls -la /var/data'
DATA_DIR=<не задан, по умолчанию /data>
Filesystem      Size  Used Avail Use% Mounted on
overlay        1007G   69G  887G   8% /                    ← /data - слой контейнера
/dev/sdf       1007G   69G  887G   8% /var/data            ← том здесь, и он пустой
total 8
$ kubectl get pod calc-0 -n demo -o jsonpath='{.spec.containers[0].volumeMounts}'
[{"mountPath":"/var/data","name":"data"},...]

$ kubectl delete pod calc-0 -n demo && kubectl wait ...
$ curl http://localhost:5000/stats
{"count":0,"data_dir":"/data","file_exists":false,...,"hostname":"calc-0"}
```
Приложение пишет в `/data` (по умолчанию `DATA_DIR=/data`), а PVC смонтирован
в `/var/data`. Сразу после записи `count` = 1, и кажется, что всё работает, но
файл лежит в overlay контейнера и пропадает с подом. Исправила
`mountPath: /data`.

**Шаг 3. Проверка после починки:**
```
$ kubectl get pods,pvc -n demo
NAME         READY   STATUS    RESTARTS   AGE
pod/calc-0   1/1     Running   0          0s
pod/calc-1   1/1     Running   0          34s
persistentvolumeclaim/data-calc-0   Bound    pvc-8d95091b-...   100Mi   RWO   standard
persistentvolumeclaim/data-calc-1   Bound    pvc-23155dc5-...   100Mi   RWO   standard
$ kubectl get endpoints calc-headless -n demo
calc-headless   10.244.0.64:5000,10.244.0.65:5000

$ curl "http://localhost:5000/calc?op=add&a=5&b=5"
{"hostname":"calc-0","result":10.0}
$ kubectl delete pod calc-0 -n demo
$ kubectl wait --for=condition=Ready pod/calc-0 -n demo --timeout=60s
pod/calc-0 condition met
$ curl -s http://localhost:5000/stats | grep count
{"count":1,...}
$ kubectl exec calc-0 -n demo -- df -h /data
/dev/sdf       1007G   69G  887G   8% /data
```
(Обновление шаблона StatefulSet прошло в обратном порядке: сначала `calc-1`,
потом `calc-0` - видно по AGE.)

Исправленные манифесты - [broken-fixed/](broken-fixed/), поломки помечены
комментариями «ПОЛОМКА N».

| # | Уровень | Симптом в kubectl | Причина (строка манифеста) | Фикс | Как проверить |
|---|---|---|---|---|---|
| 1 | заявка (PVC) | `calc-0` и `data-calc-0` в `Pending`; `ProvisioningFailed: storageclass "fast-ssd" not found`; `FailedScheduling: pod has unbound immediate PersistentVolumeClaims`; `calc-1` не создан | `volumeClaimTemplates[].spec.storageClassName: fast-ssd` | `storageClassName: standard`; т.к. поле неизменяемо - удалить StatefulSet и Pending-PVC, применить заново | `kubectl get pvc` → `Bound`, поды `Running` |
| 2 | объект (Service) | поды Running, а `endpoints calc-headless <none>`; DNS `calc-0.calc-headless...` → `Name or service not known`; `describe pod -l app=calc-app` → No resources | `selector: app: calc-app` в Service, у подов `app: calc` | `selector: app: calc` | `get endpoints` → два IP; `calc-N.calc-headless` резолвится |
| 3 | монтирование | всё Running/Bound, но после `delete pod` `count: 0`; `df` - `/data` на overlay, том в `/var/data` и пустой | `volumeMounts[].mountPath: /var/data`, а приложение пишет в `DATA_DIR=/data` | `mountPath: /data` (или `DATA_DIR=/var/data`) | запись → `delete pod` → `count: 1`; `df /data` показывает том |

## Задание 12. Разбор и финальный челлендж

### Часть 1. Разбор инцидента

1. **Три уровня и порядок поиска.** **Заявка** (PVC: Bound ли, есть ли такой
   класс, хватает ли размера/режима) → **объект** (StatefulSet/Service:
   создаются ли поды, совпадают ли selector и метки, есть ли endpoints) →
   **монтирование** (тот ли путь, пишет ли приложение в том). Порядок - от
   того, что блокирует запуск, к тому, что тихо портит данные: пока PVC
   Pending, под не стартует и дальше смотреть нечего; когда поды запустились
   - проверяем, видны ли они сервису; последним - пишутся ли данные туда,
   где они переживут под.
2. **`get` или `describe` для Pending-PVC?** **`describe`.** `get` показывает
   только факт `Pending` и класс `fast-ssd` - причину пришлось бы угадывать.
   `describe` выводит Events с точным текстом: `storageclass.storage.k8s.io
   "fast-ssd" not found`. Events - это и есть ответ почему.
3. **«Данные пропали» vs «данные пишутся не туда».** Посмотреть, куда
   приложение пишет и что на самом деле смонтировано: `/stats` (или конфиг
   приложения) → путь `history_file`; `kubectl get pod -o jsonpath=
   '{..volumeMounts}'` → куда смонтирован том; `df -h <путь>` внутри пода:
   `overlay` = слой контейнера, устройство = том. Ещё признак - заглянуть в
   сам том (`ls` по `mountPath` или на узле в каталоге PV): если он пустой, а
   приложение "успешно пишет" - данные идут мимо. Если же том на месте, но
   файлы с него исчезли (удалили PVC, `Delete`-политика, новый PVC с новым PV)
   - данные действительно пропали.

### Часть 2. Финальный челлендж

Манифест - [final.yaml](final.yaml): Namespace, headless Service
`calc-headless`, StatefulSet `calc` (2 реплики, `calc-app:v4`, PVC на 100Mi
класса `standard` в `/data`, `DATA_DIR=/data` явно, liveness и readiness на
`/health`).
```
$ kubectl delete namespace demo
$ kubectl apply -f final.yaml
namespace/demo created
service/calc-headless created
statefulset.apps/calc created
partitioned roll out complete: 2 new pods have been updated...
готово за 2 с

$ kubectl get pods,pvc -n demo
NAME         READY   STATUS    RESTARTS   AGE
pod/calc-0   1/1     Running   0          2s
pod/calc-1   1/1     Running   0          1s

NAME                                STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-calc-0   Bound    pvc-7697b9ff-6edf-4ef8-aee0-a82babc8f8f7   100Mi      RWO            standard
persistentvolumeclaim/data-calc-1   Bound    pvc-e91c484b-5603-440c-856b-6845c9d0713d   100Mi      RWO            standard

$ kubectl port-forward calc-1 5000:5000 -n demo &
$ curl "http://localhost:5000/calc?op=mul&a=7&b=7"
{"hostname":"calc-1","result":49.0}
$ kubectl delete pod calc-1 -n demo
$ kubectl wait --for=condition=Ready pod/calc-1 -n demo --timeout=60s
pod/calc-1 condition met
$ kubectl port-forward calc-1 5000:5000 -n demo &
$ curl -s http://localhost:5000/stats | grep count
"count":1
$ curl http://localhost:5000/history
{"count":1,"last":["2026-12-06T15:06:48 calc-1 mul 7.0 7.0 = 49.0"]}

$ kubectl describe pod calc-1 -n demo | grep -E "Liveness|Readiness"
    Liveness:       http-get http://:5000/health delay=0s timeout=2s period=10s successThreshold=1 failureThreshold=3
    Readiness:      http-get http://:5000/health delay=0s timeout=1s period=5s successThreshold=1 failureThreshold=3
```
При `kubectl delete namespace demo` перед челленджем удалились и все PVC
namespace, а с ними и их PV - `kubectl get pv` → `No resources found`.

### Часть 3. Челлендж со звёздочкой: PostgreSQL

Манифест - [postgres.yaml](postgres.yaml): headless Service `postgres`,
StatefulSet `postgres` (`postgres:16`, пароль из Secret, `PGDATA` в
подкаталоге тома, readiness/liveness `pg_isready`, PVC `pgdata` на 1Gi).
Secret создан командой со случайным значением, манифест на него только ссылается.
```
$ kubectl create secret generic postgres-secret -n demo \
    --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 18)"
$ kubectl apply -f postgres.yaml
service/postgres created
statefulset.apps/postgres created
partitioned roll out complete: 1 new pods have been updated...

$ kubectl get pods,pvc -n demo -l app=postgres
pod/postgres-0   1/1     Running   0          6s
pgdata-postgres-0   Bound    pvc-2f3b42c4-c3d8-4b45-920e-8e64aea0ca57   1Gi   RWO   standard

$ kubectl exec postgres-0 -n demo -- psql -U postgres \
    -c "CREATE TABLE calc_history(id serial PRIMARY KEY, expr text, result numeric);" \
    -c "INSERT INTO calc_history(expr,result) VALUES ('6*7',42),('7*7',49);" \
    -c "SELECT * FROM calc_history;"
CREATE TABLE
INSERT 0 2
 id | expr | result
----+------+--------
  1 | 6*7  |     42
  2 | 7*7  |     49
(2 rows)

$ kubectl delete pod postgres-0 -n demo
$ kubectl wait --for=condition=Ready pod/postgres-0 -n demo --timeout=120s
uid: c930e227-9fb5-4746-98a8-ce642553fa45 -> 4c7ea2a2-75a5-44a2-967e-551098a0b1f6
$ kubectl exec postgres-0 -n demo -- psql -U postgres -c "SELECT * FROM calc_history;"
 id | expr | result
----+------+--------
  1 | 6*7  |     42
  2 | 7*7  |     49
(2 rows)

$ kubectl logs postgres-0 -n demo
LOG:  database system was shut down at 2026-12-06 15:08:27 UTC
LOG:  database system is ready to accept connections
```
Таблица пережила пересоздание пода. По логу видно, что PostgreSQL, в отличие
от Flask-калькулятора, корректно обработал SIGTERM и завершился чисто.

### Часть 4. Вопросы на выход

1. **emptyDir vs hostPath: время жизни?** emptyDir живёт столько же, сколько
   под: переживает рестарт контейнера, удаляется вместе с подом. hostPath
   живёт столько же, сколько узел: переживает удаление пода, но доступен 
   только подам на этом же узле, Kubernetes его не удаляет никогда.
2. **Кто кого заказывает?** **PVC → PV**: приложение через PVC заказывает
   хранилище, а кластер подбирает подходящий существующий PV или
   (через StorageClass) создаёт новый. Под ссылается только на PVC.
3. **Retain vs Delete?** При удалении PVC: **Retain** - PV остаётся в
   `Released` вместе с данными, повторно не выдаётся, пока администратор не
   разберётся (не уберёт `claimRef`); **Delete** - PV и реальное хранилище
   удаляются вместе с заявкой. Delete - по умолчанию у динамических томов.
4. **RWO ограничивает под или узел?** **Узел**: том монтируется на
   чтение-запись одним узлом, подов на нём может быть сколько угодно
   (задание 7). Ограничение один под - режим `ReadWriteOncePod`.
5. **Три свойства StatefulSet сверх Deployment?** Стабильная сетевая
   идентичность (постоянные имена `calc-N` и DNS через headless Service),
   стабильное хранилище на каждый под (`volumeClaimTemplates` →
   `data-calc-N`), упорядоченные развёртывание, масштабирование и
   обновление (и не больше одного пода с данным именем одновременно).
6. **Почему PVC переживают StatefulSet?** У PVC нет владельца-StatefulSet, а
   `persistentVolumeClaimRetentionPolicy` по умолчанию `Retain` и при
   удалении, и при scale down. Данные - самое ценное в stateful-приложении,
   поэтому их удаление сделано отдельным осознанным действием, а
   пересозданный StatefulSet подхватывает старые диски по имени.

## Вывод

Лучше всего разницу между томами я увидела на /crash. Без тома история сразу обнулилась. С emptyDir она пережила перезапуск контейнера, но пропала после удаления пода. С hostPath файл сохранился, потому что в моём minikube всего один узел.

Со StatefulSet я проверила уже другое. После пересоздания calc-1 у него поменялся IP, но остались имя, заявка data-calc-1 и своя история. Теперь при пустом /stats я бы сначала проверила, какой том подключён и куда приложение пишет файл.

---

**Файлы:**
[deployment-v4.yaml](deployment-v4.yaml) ·
[deployment-emptydir.yaml](deployment-emptydir.yaml) ·
[deployment-hostpath.yaml](deployment-hostpath.yaml) ·
[pv.yaml](pv.yaml) ·
[pvc.yaml](pvc.yaml) ·
[deployment-pvc.yaml](deployment-pvc.yaml) ·
[pvc-dynamic.yaml](pvc-dynamic.yaml) ·
[service-headless.yaml](service-headless.yaml) ·
[statefulset.yaml](statefulset.yaml) ·
[broken-fixed/](broken-fixed/) ·
[final.yaml](final.yaml) ·
[postgres.yaml](postgres.yaml)
