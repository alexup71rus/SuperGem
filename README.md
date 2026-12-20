# SuperGem

**SuperGem объединяет MCP, навыки и базу знаний в одном чате на iPhone.** Помощник может искать информацию в ваших документах и офлайн-справочниках Kiwix, а через MCP — выполнять действия в подключённых сервисах. Для повторяющихся задач достаточно один раз описать в навыке, что делать и в каком виде показывать результат.

Например, создайте навык «План поездки», который найдёт в ваших файлах билеты и бронирования и соберёт расписание с адресами и временем заезда. Затем в том же чате попросите добавить события в календарь, подключённый через MCP.

Модель можно запустить прямо на iPhone или подключить по API.

### Поездка в Казань

План по билету и брони, встречи из тестового календаря через MCP и погода в городе на сегодня.

<p align="center">
  <a href="Screenshots/Chat/TripPlan.png"><img src="Screenshots/Chat/TripPlan.png" width="31%" alt="Навык «План поездки» находит в документах время отправления поезда, адрес отеля и условия заезда"></a>&nbsp;
  <a href="Screenshots/Chat/CalendarMCP.png"><img src="Screenshots/Chat/CalendarMCP.png" width="31%" alt="Вызов MCP и расписание из демонстрационного календаря на 16 мая"></a>&nbsp;
  <a href="Screenshots/Chat/Forecast.png"><img src="Screenshots/Chat/Forecast.png" width="31%" alt="Прогноз погоды в Казани на три дня"></a>
</p>

### Офлайн-Википедия, курс доллара и звёздное небо

<p align="center">
  <a href="Screenshots/Chat/Kiwix.png"><img src="Screenshots/Chat/Kiwix.png" width="31%" alt="Ответ о Байкале со ссылкой на статью из офлайн-Википедии Kiwix"></a>&nbsp;
  <a href="Screenshots/Chat/ExchangeRate.png"><img src="Screenshots/Chat/ExchangeRate.png" width="31%" alt="График курса доллара за месяц по данным Банка России с выбором даты"></a>&nbsp;
  <a href="Screenshots/Chat/SkyMap.png"><img src="Screenshots/Chat/SkyMap.png" width="31%" alt="Карта звёздного неба над Москвой с временем восхода и заката"></a>
</p>

<details>
<summary>Ещё три примера — разбор вложений, рецепт с пересчётом порций и бросок кубиков</summary>

<p align="center">
  <a href="Screenshots/Chat/Attachments.png"><img src="Screenshots/Chat/Attachments.png" width="31%" alt="Короткая памятка из двух прикреплённых файлов с билетом и бронью"></a>&nbsp;
  <a href="Screenshots/Chat/Recipe.png"><img src="Screenshots/Chat/Recipe.png" width="31%" alt="Ингредиенты карбонары, кнопки выбора порций и пищевая ценность"></a>&nbsp;
  <a href="Screenshots/Chat/Dice.png"><img src="Screenshots/Chat/Dice.png" width="31%" alt="Три шестигранных кубика, результат каждого броска и сумма"></a>
</p>
</details>

## Как начать

1. [Установите SuperGem через Xcode](docs/build.md). Понадобятся Mac и iPhone с iOS 18 или новее.
2. [Выберите модель](docs/models.md). Для начала попробуйте Gemma 4 E2B или LFM3‑VL 2B.
3. Нажмите «Курс доллара» в новом чате и отправьте запрос. На графике можно выбрать любую точку и посмотреть курс на эту дату.

[Руководство](docs/README.md) · [База знаний](docs/knowledge.md) · [Навыки и MCP](docs/skills.md) · [Лицензия MIT](LICENSE)

[SuperGem Studio для Mac](Studio/README.md) забирает текущий чат с iPhone вместе с вызовами и результатами инструментов. В Studio можно исправить реплики, выбрать несколько наборов и обучить LoRA или [дообучить готовую версию с повтором прошлых диалогов](Studio/README.md#дообучение-lora). Готовые LoRA можно передать по USB или [открыть через «Файлы» на iPhone](docs/models.md#импорт-lora). Для совместимых LFM и Qwen в Studio доступен выбор блоков и проекций. Обучение Qwen и Gemma экспериментальное.
