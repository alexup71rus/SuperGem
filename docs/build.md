[SuperGem](../README.md) / [Руководство](README.md)

# Сборка и установка

## На iPhone

Для сборки нужны macOS, Xcode и iPhone с iOS 18 или новее. Из корня проекта выполните `Scripts/bootstrap.sh`, затем откройте `SuperGem.xcodeproj`. Скрипт скачивает закреплённые версии llama.cpp, [LiteRT-LM 0.20.1](https://github.com/google-ai-edge/LiteRT-LM/releases/tag/v0.20.1) и CoreKiwix и проверяет SHA-256. Xcode получает ZIPFoundation через Swift Package Manager.

Для установки на свой iPhone задайте команду подписи Apple и уникальный Bundle ID в Xcode или создайте рядом с `Signing.xcconfig` файл `Signing.local.xcconfig`. Git игнорирует локальный файл. Замените оба значения своими.

```xcconfig
DEVELOPMENT_TEAM = YOURTEAMID
SUPERGEM_BUNDLE_ID = com.example.supergem
```

## На симуляторе

Для локальной генерации на симуляторе выполните `Scripts/bootstrap.sh --simulator`. Понадобится CMake. Готовый архив llama.cpp содержит только сборки для устройства и macOS, скрипт собирает вариант для симулятора из того же выпуска.

## Проверки

Тесты iOS запускаются через Product → Test. Тесты стартовых примеров обращаются к Банку России и Open-Meteo. Тесты с реальными весами пропускаются, если соответствующие модели не загружены на выбранное устройство. Для проверки пары файлов на Mac запустите `Scripts/local-smoke.sh /путь/к/модели.gguf /путь/к/mmproj.gguf`. Дополнительные проверки выполняют `Scripts/markdown-smoke.sh`, `Scripts/skills-smoke.sh`, `Scripts/local-smoke.sh` и `Scripts/local-smoke.sh /путь/к/LFM2.5-1.2B-Instruct-Q4_K_M.gguf`.

Проверка поиска на Mac — `Scripts/kiwix-smoke.sh`. Скрипт использует небольшие тестовые архивы openZIM. Путь к русскому `wikipedia_ru_top_mini_2026-10.zim` можно передать первым аргументом для дополнительных проверок. Этот выпуск нужен для интеграционных тестов чата Kiwix с LFM3-VL и Gemma 4 E2B и E4B.

## Лицензия

Код SuperGem распространяется по [лицензии MIT](../LICENSE). Если вы распространяете форк, копию или существенную часть проекта, сохраните текст лицензии и уведомление об авторстве `alexup71rus`.

Зависимости, модели и архивы Kiwix имеют собственные лицензии. Условия библиотек собраны в [SuperGem/Licenses](../SuperGem/Licenses). [Шаблон Google для Gemma 4 E2B и E4B](../SuperGem/Engines/Gemma4Template/README.md) и его лицензия Apache 2.0 входят в ресурсы приложения. Перед распространением собранного приложения проверьте требования GPL для [компонентов CoreKiwix](../SuperGem/Licenses/CoreKiwix.txt).
