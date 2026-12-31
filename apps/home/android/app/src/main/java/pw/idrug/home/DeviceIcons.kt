package pw.idrug.home

// Same local hostname heuristics as the web panel. No external icon lookup.
private val matches = listOf(
    Regex("""watch|smart ?band|mi ?band|garmin|часы|браслет""") to R.drawable.hp_watch,
    Regex("""ipad|tablet|galaxy ?tab|pixel ?tab|sm (t|x)\d{3}|kindle|pocketbook|планшет|айпад""") to R.drawable.hp_tablet,
    Regex("""airpods|headphones|headset|galaxy ?buds|pixel ?buds|наушник|гарнитур""") to R.drawable.hp_headset,
    Regex("""play ?station|xbox|nintendo|steam ?deck|gamepad|(?:^| )ps[345](?: |$)|геймпад|консол""") to R.drawable.hp_gamepad,
    Regex("""projector|xgimi|проектор""") to R.drawable.hp_projector,
    Regex("""apple ?tv|chromecast|fire ?tv|roku|mi ?box|tv ?box|shield ?tv|медиаплеер|приставк""") to R.drawable.hp_streamer,
    Regex("""smart ?tv|webos|bravia|телевизор|телек|(?:^| )(?:тв|tv)(?: |$)""") to R.drawable.hp_tv,
    Regex("""printer|laserjet|officejet|deskjet|pixma|epson|brother (?:hl|dcp|mfc)|принтер|мфу""") to R.drawable.hp_printer,
    Regex("""camera|webcam|ip ?cam|cctv|reolink|hikvision|dahua|камера|домофон""") to R.drawable.hp_camera,
    Regex("""vacuum|roborock|roomba|пылесос""") to R.drawable.hp_vacuum,
    Regex("""bulb|yeelight|ламп|светильник""") to R.drawable.hp_bulb,
    Regex("""speaker|homepod|sonos|echo dot|nest audio|sberboom|yandex ?station|колонк|алиса|станция|капсула""") to R.drawable.hp_speaker,
    Regex("""router|openwrt|keenetic|mikrotik|cudy|repeater|роутер|маршрутизатор|репитер""") to R.drawable.hp_router,
    Regex("""smart ?home|home ?assistant|homebridge|zigbee|aqara|shelly|tuya|esphome|esp32|умный дом|датчик|розетк|(?:^| )hub(?: |$)""") to R.drawable.hp_hub,
    Regex("""server|diskstation|synology|truenas|qnap|raspberry ?pi|сервер|хранилище|(?:^| )nas(?: |$)""") to R.drawable.hp_server,
    Regex("""laptop|notebook|macbook|thinkpad|ideapad|zenbook|chromebook|ноут|макбук""") to R.drawable.hp_laptop,
    Regex("""desktop|imac|mac mini|workstation|компьютер|(?:^| )(?:pc|пк)(?: |$)""") to R.drawable.hp_desktop,
    Regex("""phone|pixel|galaxy|sm [ags]\d{3}|redmi|poco|oneplus|realme|телефон|смартфон|айфон""") to R.drawable.hp_phone,
)
private val punctuation=Regex("[^a-zа-яё0-9]+")
internal fun deviceIcon(alias:String,hostname:String):Int {
    for (name in listOf(alias,hostname)) {
        if (name.isBlank()) continue
        val plain=name.lowercase().replace(punctuation," ").trim()
        matches.firstOrNull { it.first.containsMatchIn(plain) }?.let { return it.second }
    }
    return R.drawable.ic_devices
}
