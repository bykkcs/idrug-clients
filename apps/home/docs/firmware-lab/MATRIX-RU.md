# Матрица фактически собранных образов

19 точных профилей для 18 моделей. Все данные по RAM/flash — номинальные для указанной поддержанной ревизии, не измерение физического экземпляра. Последняя колонка до стенда везде нулевая. Разделы, их байтовые смещения/размеры из официального DTB и точные SHA — в resources/boards.json архива 00; все параметры профилей — в подписанном resources/profiles.json того же архива. Номинальный flash не равен доступному месту в overlay.

| № | Модель OpenWrt / точный board | RAM / flash, МиБ¹ | Sysupgrade, МиБ | Проверка файла, DTB и rootfs | Физический стенд |
|---:|---|---:|---:|---|---|
| 1 | Keenetic KN-3711<br>`keenetic,kn-3711` | [512 / 128](https://github.com/openwrt/openwrt/commit/9241f29c0eed40d16f7eb913ef3514e59a0f704c) | 23.73 | PASS | не проверен |
| 2 | Keenetic KN-3811<br>`keenetic,kn-3811` | [512 / 256](https://github.com/openwrt/openwrt/commit/d087a79b7b03fe93a221fd6246ce437c5c5325c3) | 23.89 | PASS | не проверен |
| 3 | Keenetic KN-3911<br>`keenetic,kn-3911` | [512 / 128](https://github.com/openwrt/openwrt/commit/5a4eb56a7bc7d1d8028d103d50b0dba2ff7808c4) | 23.78 | PASS | не проверен |
| 4 | Cudy WR3000S v1<br>`cudy,wr3000s-v1` | [256 / 128](https://github.com/openwrt/openwrt/commit/faf4b3e0f7a583a8fa1a65b302ac74457e48575f) | 23.73 | PASS | не проверен |
| 5 | Cudy WR3000H v1<br>`cudy,wr3000h-v1` | [256 / 128](https://github.com/openwrt/openwrt/commit/9d66b8b312fb6a4087244ee3ee10e1ba1623df81) | 23.74 | PASS | не проверен |
| 6 | Cudy WR3000P v1<br>`cudy,wr3000p-v1` | [512 / 128](https://github.com/openwrt/openwrt/commit/04e9d154f209c0390d962c10e75ed3c49bd5a9e9) | 23.89 | PASS | не проверен |
| 7 | ASUS RT-AX52<br>`asus,rt-ax52` | [256 / 128](https://lists.infradead.org/pipermail/lede-commits/2025-April/025087.html) | 23.73 | PASS | не проверен |
| 8 | ASUS RT-AX59U<br>`asus,rt-ax59u` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2024-January/019852.html) | 24.35 | PASS | не проверен |
| 9 | ASUS TUF-AX4200<br>`asus,tuf-ax4200` | [512 / 256](https://lists.infradead.org/pipermail/lede-commits/2023-March/017680.html) | 24.36 | PASS | не проверен |
| 10 | ASUS TUF-AX6000<br>`asus,tuf-ax6000` | [512 / 256](https://lists.infradead.org/pipermail/lede-commits/2023-December/019764.html) | 24.36 | PASS | не проверен |
| 11 | MERCUSYS MR80X v3<br>`mercusys,mr80x-v3` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2025-April/024931.html) | 23.73 | PASS | не проверен |
| 12 | MERCUSYS MR90X v1<br>`mercusys,mr90x-v1` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2023-July/018858.html) | 24.20 | PASS | не проверен |
| 13 | Xiaomi Mi Router AX3000T<br>`xiaomi,mi-router-ax3000t` | [256 / 128](https://toh.openwrt.org/?brand=xiaomi&view=normal) | 23.74 | PASS | не проверен |
| 14 | Xiaomi Redmi Router AX6000 (stock layout)<br>`xiaomi,redmi-router-ax6000-stock` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2022-October/016044.html) | 24.20 | PASS | не проверен |
| 15 | GL.iNet GL-MT3000<br>`glinet,gl-mt3000` | [512 / 256](https://lists.infradead.org/pipermail/lede-commits/2023-May/018362.html) | 23.89 | PASS | не проверен |
| 16 | GL.iNet GL-MT6000<br>`glinet,gl-mt6000` | [1024 / 8192](https://lists.infradead.org/pipermail/lede-commits/2023-December/019756.html) | 24.87 | PASS | не проверен |
| 17 | netis NX31<br>`netis,nx31` | [256 / 128](https://lists.infradead.org/pipermail/lede-commits/2025-April/024890.html) | 25.25 | PASS | не проверен |
| 18 | TP-Link Archer AX80 v1 (EU)<br>`tplink,archer-ax80-v1-eu` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2026-January/029062.html) | 24.36 | PASS | не проверен |
| 19 | TP-Link Archer AX80V1<br>`tplink,archer-ax80-v1` | [512 / 128](https://lists.infradead.org/pipermail/lede-commits/2025-June/025795.html) | 24.36 | PASS | не проверен |

¹ Для GL-MT6000 производитель указывает 1 GB RAM / 8 GB eMMC; 1024/8192 здесь — обозначение класса ёмкости, а не измеренный доступный размер.
