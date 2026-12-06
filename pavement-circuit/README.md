# Pavement Circuit

Аркада про курицу, которая прыгает через дороги, реки и железнодорожные переезды. Для движения используй стрелки или WASD.

## Как играть

- **Скачать для Windows, macOS или Linux.** Выберите ZIP для своей системы в разделе Assets, распакуйте его и запустите приложение. [Готовые сборки Pavement Circuit v0.1.0](https://github.com/Meatware-Engineering/qwen4-test/releases/tag/pavement-circuit-v0.1.0).
- **Играть онлайн.** Откройте игру в браузере с WebGL 2. [Играть в браузере](https://meatware-engineering.github.io/qwen4-test/pavement-circuit/).

Для готовых сборок устанавливать Godot не нужно.

## Скриншоты

![Стартовый экран Pavement Circuit](docs/screenshots/01-title-pavement-circuit.png)

![Курица переправляется по брёвнам](docs/screenshots/02-river-crossing.png)

![Поезд проходит через переезд](docs/screenshots/03-rail-crossing-train.png)

## Для разработчиков: запуск и сборка из исходников

Установите Godot 4.7.2 stable без .NET и шаблоны экспорта той же версии. Выполните команды из папки `pavement-circuit`.

```sh
godot --headless --editor --path . --import --quit
godot --path .
```

Для сборки из POSIX-оболочки сначала создайте папки назначения. Те же пресеты доступны в Godot через Project → Export.

```sh
mkdir -p dist/{linux,windows,macos,web}
touch dist/.gdignore
godot --headless --path . --export-release Linux
godot --headless --path . --export-release 'Linux x86_64'
godot --headless --path . --export-release Windows
godot --headless --path . --export-release macOS
godot --headless --path . --export-release Web
```

### Локальный запуск Web-сборки

Для Web распакуйте весь архив, запустите HTTP-сервер из каталога с `index.html` и откройте локальный адрес в браузере с WebGL 2.

```sh
python3 -m http.server 8080 --bind 127.0.0.1
```

Материалы проекта распространяются по [MIT](../LICENSE). Сборки включают уведомления о лицензиях [Godot Engine](https://godotengine.org/license/).
