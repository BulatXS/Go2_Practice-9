# Практическое занятие №9
# Саттаров Булат Рамилевич ЭФМО-01-25
# Реализация распределённого кэша (Redis)

---

## 1. Ключи кэша и их формирование

В данной работе кэшируется чтение отдельной задачи по идентификатору.

Используемый формат ключа:

```text
tasks:task:<id>
```

Пример ключа:

```text
tasks:task:t_001
```

Формирование выполняется в сервисном слое. К идентификатору задачи добавляется фиксированный префикс `tasks:task:`.  
Такой подход удобен по двум причинам:

- ключи становятся однозначными
- по префиксу легко понять, к какому типу данных относится запись в Redis


![taskKey.png](docs/screenshots/taskKey.png)

---

## 2. Реализация cache-aside

В сервисе `tasks` реализована стратегия **cache-aside**.

Алгоритм работы для запроса `GET /v1/tasks/{id}`:
![get_by_id_with_redis.png](docs/screenshots/get_by_id_with_redis.png)
1. Формируется ключ вида `tasks:task:<id>`
2. Сервис пытается получить значение из Redis
3. Если значение найдено:
    - выполняется десериализация JSON
    - объект сразу возвращается клиенту
    - в логах фиксируется `cache hit`
4. Если значение не найдено:
    - сервис идёт в PostgreSQL
    - получает задачу из базы данных
    - сериализует её в JSON
    - записывает результат в Redis с TTL
    - возвращает ответ клиенту
    - в логах фиксируется `cache miss`

Таким образом, Redis используется как ускоритель чтения, но не является источником истины.  
Источником истины остаётся база данных PostgreSQL.

---

## 3. TTL и jitter

В работе используются следующие параметры:

![ttl_jitter.png](docs/screenshots/ttl_jitter.png)

Это означает:

- базовый TTL равен 120 секундам
- к нему добавляется случайный разброс от 0 до 30 секунд

Итоговый TTL вычисляется по схеме:

```text
TTL = 120 + rand(0..30)
```
![ttl_formula.png](docs/screenshots/ttl_formula.png)

### TTL
TTL нужен для того, чтобы:
- данные не хранились в кэше бесконечно
- кэш автоматически обновлялся со временем
- устаревшие значения удалялись без ручной очистки

### Jitter
Jitter нужен для предотвращения ситуации, когда большое количество ключей истекает одновременно.  
Если всем ключам задать одинаковый TTL, то в один момент они могут разом исчезнуть из кэша, и тогда возрастёт нагрузка на базу данных.

Небольшой случайный разброс TTL позволяет распределить истечение ключей по времени.

---

## 4. Инвалидация кэша при update/delete

При изменении данных используется простая политика инвалидации:  
**«изменил — сбросил»**.
![invalidate.png](docs/screenshots/invalidate.png)
После успешного изменения задачи выполняется удаление соответствующего ключа из Redis:

```text
tasks:task:<id>
```

Это делается в следующих сценариях:

- `PATCH /v1/tasks/{id}`
- `DELETE /v1/tasks/{id}`


После изменения данных в базе старое значение в Redis уже может быть неактуальным,
поэтому кэш не обновляется вручную, а просто удаляется,
при следующем чтении задача снова будет загружена из БД и заново записана в Redis


---

## 5. Деградация при недоступности Redis

Деградация:
1. Redis работает
    - сервис использует кэш
2. Redis недоступен
    - сервис переходит на чтение из базы данных
    - пользователю всё равно возвращается корректный ответ

Это проявляется таким образом:
- при остановке контейнера Redis запросы продолжают выполняться
- в логах появляются сообщения `redis get error` и `redis set error`
- HTTP-ответ остаётся `200 OK`

---

## 6. Команды запуска Redis стенда и примеры запросов

### 6.1. Запуск стенда

Из папки `deploy`:

```bash
cd deploy
cp .env.example .env
docker compose up -d --build
docker compose ps
```

В compose поднимаются сервисы:
- redis
- postgres
- auth
- tasks
- nginx

![redis_docker.png](docs/screenshots/redis_docker.png)
---

### 6.2. Получение cookies для работы с API

```bash
curl -k -i -X POST https://localhost:8443/v1/auth/login \
  -H "Content-Type: application/json" \
  -c cookies.txt \
  -d '{"username":"student","password":"student"}'
```

Получение CSRF токена:

```bash
TOKEN=$(awk '$6=="csrf_token"{print $7}' cookies.txt)
echo $TOKEN
```

---

### 6.3. Создание задачи

```bash
curl -k -i -X POST https://localhost:8443/v1/tasks \
  -H "Content-Type: application/json" \
  -H "X-CSRF-Token: $TOKEN" \
  -b cookies.txt \
  -d '{"title":"Cache","description":"Redis","due_date":"2026-01-20"}'
```

После создания используется идентификатор задачи, например `t_001`.

---

### 6.4. Проверка hit/miss при работающем Redis

Первый запрос:

```bash
curl -k -i https://localhost:8443/v1/tasks/t_001 -b cookies.txt
```

Второй запрос:

```bash
curl -k -i https://localhost:8443/v1/tasks/t_001 -b cookies.txt
```
![requests_redis_up.png](docs/screenshots/requests_redis_up.png)


Для просмотра логов:

```bash
docker logs -f pr9-tasks
```
![requests_redis_up_logs.png](docs/screenshots/requests_redis_up_logs.png)

Кэш работает:
- первый запрос: `cache miss`
- второй запрос: `cache hit`

### 6.5. Проверка деградации при остановке Redis

Остановка Redis:

```bash
docker stop pr9-redis
```

После этого снова выполняется запрос:

```bash
curl -k -i https://localhost:8443/v1/tasks/t_001 -b cookies.txt
```
![request_redis_down.png](docs/screenshots/request_redis_down.png)

Кеш не работает, но:
- сервис не падает
- ответ по-прежнему возвращается с кодом `200 OK`
- в логах появляются ошибки Redis
- данные берутся из PostgreSQL

Для просмотра логов:

```bash
docker logs -f pr9-tasks
```

![request_redis_down_logs.png](docs/screenshots/request_redis_down_logs.png)

---

