<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="المنصة"
      src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
  /></a>
  <a href="https://x.com/kunchenguid"
    ><img
      alt="X"
      src="https://img.shields.io/badge/X-@kunchenguid-black?style=flat-square"
  /></a>
  <a href="https://discord.gg/Wsy2NpnZDu"
    ><img
      alt="Discord"
      src="https://img.shields.io/discord/1439901831038763092?style=flat-square&label=discord"
  /></a>
</p>

<h3 align="center" dir="rtl">تحدّث إلى وكيل واحد. وسلّم العمل مع فريق كامل.</h3>

<p align="center"><a href="README.md">English</a> · <strong>العربية</strong> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - تحدّث إلى وكيل واحد وسلّم العمل مع فريق كامل" src="assets/banner.png" width="100%" />
</p>

<div dir="rtl">

أخبر وكيلاً واحداً بما تريد إنجازه.
يدير لك فريقاً من الوكلاء، يعمل كل منهم في شجرة عمل Git نظيفة ومستقلة، ثم يقدّم لك طلبات سحب جاهزة للمراجعة.

يعمل مع Claude Code وGrok وPi وOh My Pi وCodex وOpenCode وCursor وAntigravity على macOS وLinux.

## البدء

<div dir="ltr">

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

</div>

تحتاج إلى Git وواجهة GitHub لسطر الأوامر بعد تسجيل الدخول (`gh auth login`) وإلى أحد الوكلاء المذكورين أعلاه.
يتحقق المساعد الأول من بقية المتطلبات ويعرض تثبيت ما ينقص بعد موافقتك.

شغّل وكيلاً آخر في المجلد نفسه باستخدام `grok --trust` أو `pi` أو `omp`.
يسألك Pi مرة واحدة إن كنت تثق بالمجلد؛ أجب بنعم.
لكل من Codex وOpenCode وCursor وAntigravity [ملاحظة إعداد](docs/configuration.md#recommended-harnesses).

أو كلّف وكيلاً تستخدمه بالفعل بالإعداد:

```text
استنسخ المستودع https://github.com/kunchenguid/firstmate وتحقق من تثبيت Git
وgh ومن تسجيل الدخول في gh، ثم أخبرني بالأمر الذي يشغّلك داخل ذلك المجلد.
```

## لماذا تستخدمه

تشغيل وكيل برمجة واحد سهل.
عندما تريد إنجاز ثلاثة أمور في الوقت نفسه، ستتنقل بين الألسنة لمتابعة الجلسات ونسخ السياق بين المستودعات وتذكّر الطرفية التي فشل فيها الاختبار.

يغيّر firstmate طريقة العمل هذه.
تتحدث أنت إلى المساعد الأول، وهو يتولى التنسيق.

## ما الذي تحصل عليه

- **محادثة واحدة** - يوزّع المساعد الأول العمل ويتابعه حتى النهاية ولا يسألك إلا عندما يكون هناك قرار فعلي.
- **فريق يمكنك متابعته** - يعمل كل عضو في نافذة tmux أو لسان Herdr خاص به، ويمكنك التدخل في أي وقت.
- **لا تداخل بين المهام** - لكل مهمة شجرة عمل [treehouse](https://github.com/kunchenguid/treehouse) خاصة بها، لذلك تبقى الأعمال المتوازية في المستودع نفسه منفصلة.
- **إجابات إلى جانب الشيفرة** - اطلب تحقيقاً أو خطة أو تدقيقاً لتحصل على تقرير مكتوب.
- **الانتظار لا يستهلك رموزاً** - يراقب برنامج نصي الفريق ولا ينبه المساعد الأول إلا عندما يلزم تدخله.
- **يستأنف العمل بعد إعادة التشغيل** - تُحفظ الحالة كلها على القرص وتتابعها الجلسة التالية.

## ما الذي يمكنه الوصول إليه

- يقرأ المساعد الأول مشاريعك، ويجري أعضاء الفريق التعديلات، كل في شجرة عمله.
- لا يدمج طلب سحب دون موافقتك، إلا إذا فعّلت <code dir="ltr">+yolo</code> لهذا المشروع.
- يعمل كل شيء افتراضياً على حاسوبك باستخدام الوكلاء والاشتراكات التي لديك بالفعل.

لا يوجد تطبيق لتثبيته: هذا المستودع هو المنتج، وهو مجلد يحوي التعليمات والمهارات والبرامج النصية التي يتّبعها وكيلك.

## آلية العمل

<div dir="ltr">

```
                أنت (القائد)
                      │  طلبات وقرارات و«ادمج الطلب»
                      ▼
                ┌───────────┐
                │ firstmate │
                └─────┬─────┘
       ┌──────────────┴──────────────┐
       ▼              ▼              ▼
عضو في الفريق  عضو في الفريق  عضو في الفريق
        نافذة وشجرة عمل لكل عضو
       │              │              │
       ▼              ▼              ▼
طلبات سحب أو عمليات دمج محلية أو تقارير مكتوبة
```

</div>

تغطي [البنية](docs/architecture.md) الإشراف وأشجار العمل وأوضاع المشاريع والمساعدين الثانويين وRelay.

## المهارات

| الأمر | النتيجة |
| --- | --- |
| <code dir="ltr">/ahoy</code> | يلخّص ما حدث ويرشدك عبر القرارات المعلّقة |
| <code dir="ltr">/bearings</code> | يعرض موجزاً عن كل الأعمال الجارية |
| <code dir="ltr">/afk</code> | يبقي الفريق يعمل أثناء غيابك |
| <code dir="ltr">/quiet</code> | يحجب التحديثات الروتينية من المحادثة أثناء وجودك |
| <code dir="ltr">/stow</code> | يحفظ ما تعلّمته الجلسة قبل إعادة ضبطها |
| <code dir="ltr">/lavish-url &lt;url&gt;</code> | يحوّل صفحة ويب إلى عرض يمكنك إضافة ملاحظات عليه للفريق |
| <code dir="ltr">/updatefirstmate</code> | يحدّث firstmate والمساعدين الثانويين |

يستخدم Codex الرمز `$` بدلاً من `/`.
[جميع الخيارات](docs/configuration.md#built-in-skills).

## الوثائق

- [الإعداد](docs/configuration.md)، و[المساعدون الثانويون عن بُعد](docs/remote-secondmates.md)، و[Calm](docs/calm.md)، و[الصوت](docs/voice-relay.md)، و[التنبيهات](docs/wedge-alarm.md)، و[تحذيرات الاستخدام](docs/usage-warner.md)، و[سجل النشاط](docs/fleet-ledger.md)
- بيئات عمل الفريق: [tmux](docs/tmux-backend.md) افتراضياً، و[Herdr](docs/herdr-backend.md)، وبصورة تجريبية [Zellij](docs/zellij-backend.md) و[Orca](docs/orca-backend.md) و[Paradev](docs/paradev-backend.md) و[cmux](docs/cmux-backend.md) و[Paseo](docs/paseo-backend.md) و[Rex](docs/rex-backend.md) و[T3 Code](docs/t3code-backend.md) و[tern](docs/tern-backend.md) و[hc](docs/hc-backend.md)
- للقائمين على الصيانة: [كل صفحة والجمهور الموجّهة إليه](docs/documentation-audiences.md)

## المساهمة

نرحّب بالمساهمات: يشرح [CONTRIBUTING.md](CONTRIBUTING.md) سير العمل والاختبارات.

## الترخيص

[MIT](LICENSE)

## سجل النجوم

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="رسم بياني لسجل النجوم" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>

</div>
