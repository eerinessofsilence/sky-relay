# Исходные проекты и документация

Это перечень изученных решений для последующей реализации. Собственный код sky-relay распространяется на условиях [MIT](../LICENSE). Эта лицензия не распространяется на продукты, голоса и службы третьих лиц.

## Голосовые оболочки

### Avatar-stack / skydive-voice-bridge

[Снимок исходников](https://github.com/Avatar-stack/skydive-voice-bridge/tree/58df01e59810fa6845bc549d6dea2edbad48421b) — `58df01e59810fa6845bc549d6dea2edbad48421b`, MIT.

- [Providers.swift](https://github.com/Avatar-stack/skydive-voice-bridge/blob/58df01e59810fa6845bc549d6dea2edbad48421b/Sources/VoiceBridgeCore/Providers.swift#L407-L416) полезен как пример выбора voice ID, модели и потока PCM.
- [ScreenReader.swift](https://github.com/Avatar-stack/skydive-voice-bridge/blob/58df01e59810fa6845bc549d6dea2edbad48421b/Sources/VoiceBridge/ScreenReader.swift#L17-L65) показывает широкий поиск окон и OCR. В проекте требуется более узкая проверенная область и русский язык.
- [main.swift](https://github.com/Avatar-stack/skydive-voice-bridge/blob/58df01e59810fa6845bc549d6dea2edbad48421b/Sources/VoiceBridge/main.swift#L49-L87) содержит вывод реплик и асинхронную обработку. Исключить вывод текста и проверять отмену после ожидания.
- [CoreTests.swift](https://github.com/Avatar-stack/skydive-voice-bridge/blob/58df01e59810fa6845bc549d6dea2edbad48421b/Tests/VoiceBridgeCoreTests/CoreTests.swift#L74-L87) иллюстрирует подавление похожих строк при изменении цифр. Включить противоположный критерий в наши регрессионные тесты.

### datumwell / echodive

[Снимок исходников](https://github.com/datumwell/echodive/tree/886ce59587d8ad350a8643796ff507037d746b45) — `886ce59587d8ad350a8643796ff507037d746b45`, MIT.

- [Voice.swift](https://github.com/datumwell/echodive/blob/886ce59587d8ad350a8643796ff507037d746b45/Voice.swift#L211-L349) показывает выбор окна конкретного процесса и дисплея, фильтр ScreenCaptureKit и обработку свежих кадров.
- [Menu.swift](https://github.com/datumwell/echodive/blob/886ce59587d8ad350a8643796ff507037d746b45/Menu.swift#L229-L273) полезен для паузы и управления поколением сессии.
- [Speech.swift](https://github.com/datumwell/echodive/blob/886ce59587d8ad350a8643796ff507037d746b45/Speech.swift#L38-L57) относится к системной речи. Для синтеза выбран ElevenLabs.

Сравнение выполнено по исходникам. Работоспособность конкретных реализаций на текущем Mac и текущей версии Skydive предстоит подтвердить. Наличие примера не доказывает безопасность всей сборки.

## Перед переносом кода

1. Сверить полный SHA, корневую лицензию, вложенные компоненты и фактическое происхождение каждого заимствования.
2. Проверить манифест пакета, плагины сборки, зависимости, сеть, разрешения, журналирование и автозапуск. Не исполнять скрипты из репозитория до проверки.
3. Для заимствованных фрагментов сохранить обязательные copyright и полный текст соответствующей MIT-лицензии. Зафиксировать источник, коммит, изменённые файлы и характер изменений в `THIRD_PARTY_NOTICES.md` при первом переносе.
4. Перед обновлением повторить обзор разницы и регрессию. Не подтягивать автоматически незакреплённую ветку. Решение о лицензии собственного кода и публикации принимает владелец.

## Первичные источники

| Источник | Что перепроверить перед реализацией |
|---|---|
| [OpenAI — Skydive](https://learn.chatgpt.com/docs/features/skydive) | Поддерживаемые виды взаимодействия и отображения ответа |
| [OpenAI — использование Skydive на Mac и Windows](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) | Состояние микрофона, остановка и расход общего лимита при фоновом прослушивании |
| [Apple ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) | Область захвата, разрешения и совместимость API |
| [Apple Vision](https://developer.apple.com/documentation/vision) | Распознавание текста, координаты и языки на целевой ОС |
| [Apple AVFoundation](https://developer.apple.com/documentation/avfoundation) | Буферы, доступные форматы, остановка воспроизведения |
| [ElevenLabs — модели](https://elevenlabs.io/docs/overview/models) | Идентификаторы, поддержка языка и доступность |
| [ElevenLabs — потоковый синтез](https://elevenlabs.io/docs/api-reference/text-to-speech/stream) | Формат запроса, заголовки, аудиоформат и параметры хранения |
| [ElevenLabs — цены API](https://elevenlabs.io/pricing/api) | Публичный ориентир стоимости |
| [ElevenLabs — ключи](https://elevenlabs.io/docs/overview/administration/workspaces/api-keys) | Права и ограничения расхода |
| [ElevenLabs — хранение данных](https://elevenlabs.io/docs/eleven-api/resources/zero-retention-mode) | Доступность режима без хранения данных |

Пути к пользовательским инструкциям и действующим исполняемым компонентам собраны в [HARNESS.md](HARNESS.md). Они зависят от конкретной машины. Не копировать персональные настройки и данные в проект.
