# port-forward-5566

TCP port-forward از سرور ایران (`1.v2qwe.ir`) به سرور خارج (`3.v2qwe.ir`) روی پورت **5566** با استفاده از `iptables NAT`.

---

## ساختار فایل‌ها

| فایل در ریپو | مسیر نصب روی سرور |
|---|---|
| `port-forward-5566.sh` | `/root/port-forward-5566.sh` |
| `port-forward-5566.service` | `/etc/systemd/system/port-forward-5566.service` |
| `port-forward-5566.timer` | `/etc/systemd/system/port-forward-5566.timer` |
| *(auto-created by script)* | `/etc/sysctl.d/99-port-forward-5566.conf` |
| *(auto-created by script)* | `/root/.port-forward-5566.ip` (state) |
| *(optional)* | `/root/port-forward-5566.log` |

---

## نصب و فعال‌سازی

```bash
# ۱. کلون یا کپی فایل‌ها روی سرور ایران
git clone https://github.com/morteza8403/ssh-manager.git /tmp/ssh-manager
cd /tmp/ssh-manager

# ۲. اجرای اسکریپت نصب
sudo bash install.sh
```

یا نصب دستی:

```bash
# کپی اسکریپت اصلی
sudo cp port-forward-5566.sh /root/port-forward-5566.sh
sudo chmod 700 /root/port-forward-5566.sh

# کپی فایل‌های systemd
sudo cp port-forward-5566.service /etc/systemd/system/
sudo cp port-forward-5566.timer   /etc/systemd/system/

# فعال‌سازی
sudo systemctl daemon-reload
sudo systemctl enable port-forward-5566.timer
sudo systemctl start  port-forward-5566.timer

# اجرای فوری (بدون انتظار برای timer)
sudo systemctl start port-forward-5566.service
```

---

## چک کردن وضعیت

```bash
# وضعیت timer
systemctl status port-forward-5566.timer

# وضعیت آخرین اجرا
systemctl status port-forward-5566.service

# زمان اجرای بعدی
systemctl list-timers port-forward-5566.timer
```

---

## بررسی قوانین iptables

```bash
# نمایش همه قوانین nat با شماره خط
iptables -t nat -L -n --line-numbers -v

# فقط قوانین مربوط به پورت 5566
iptables -t nat -L -n --line-numbers | grep 5566

# فقط قوانین مدیریت‌شده توسط این اسکریپت
iptables -t nat -L -n --line-numbers | grep auto-forward-5566

# نمایش در قالب save (مفید برای ویرایش یا backup)
iptables-save -t nat | grep 5566
```

---

## مشاهده لاگ‌ها (debug)

```bash
# لاگ‌های جاری
journalctl -u port-forward-5566.service

# لاگ‌های live (follow)
journalctl -u port-forward-5566.service -f

# آخرین ۵۰ خط
journalctl -u port-forward-5566.service -n 50

# لاگ‌های فایل مستقیم
tail -f /root/port-forward-5566.log

# وضعیت IP فعلی (state)
cat /root/.port-forward-5566.ip

# تست DNS resolve
dig +short 3.v2qwe.ir A
```

---

## اجرای دستی برای تست

```bash
# اجرا با خروجی در ترمینال
sudo bash /root/port-forward-5566.sh

# یا از طریق systemd
sudo systemctl start port-forward-5566.service && \
  journalctl -u port-forward-5566.service -n 20
```

---

## حذف کامل (Uninstall)

```bash
# روش ۱: اسکریپت uninstall (توصیه‌شده)
sudo bash uninstall.sh

# روش ۲: دستی
sudo systemctl stop    port-forward-5566.timer
sudo systemctl stop    port-forward-5566.service
sudo systemctl disable port-forward-5566.timer
sudo systemctl disable port-forward-5566.service
sudo rm -f /etc/systemd/system/port-forward-5566.service
sudo rm -f /etc/systemd/system/port-forward-5566.timer
sudo systemctl daemon-reload

# حذف قوانین iptables با comment اختصاصی
# (با حلقه تا همه پاک شوند)
while iptables -t nat -D PREROUTING \
  $(iptables -t nat -L PREROUTING --line-numbers -n | grep auto-forward-5566 | head -1 | awk '{print $1}') 2>/dev/null; do :; done

while iptables -t nat -D POSTROUTING \
  $(iptables -t nat -L POSTROUTING --line-numbers -n | grep auto-forward-5566 | head -1 | awk '{print $1}') 2>/dev/null; do :; done

# حذف قوانین قدیمی بدون comment
iptables -t nat -D PREROUTING  -p tcp --dport 5566 -j DNAT --to-destination 46.225.88.100:5566 2>/dev/null || true
iptables -t nat -D POSTROUTING -p tcp -d 46.225.88.100 --dport 5566 -j MASQUERADE 2>/dev/null || true

# ذخیره قوانین پاک‌شده
sudo netfilter-persistent save

# حذف فایل‌ها
sudo rm -f /root/port-forward-5566.sh
sudo rm -f /root/.port-forward-5566.ip
sudo rm -f /root/port-forward-5566.log
sudo rm -f /etc/sysctl.d/99-port-forward-5566.conf

# تایید حذف
iptables -t nat -L -n | grep 5566
```

---

## نکته UDP (اختیاری)

پیاده‌سازی UDP برای پورت 5566 نیاز به تغییرات زیر دارد:

```bash
# PREROUTING UDP
iptables -t nat -A PREROUTING \
    -p udp --dport 5566 \
    -m comment --comment "auto-forward-5566-udp" \
    -j DNAT --to-destination RESOLVED_IP:5566

# POSTROUTING UDP
iptables -t nat -A POSTROUTING \
    -p udp -d RESOLVED_IP --dport 5566 \
    -m comment --comment "auto-forward-5566-udp" \
    -j MASQUERADE
```

ملاحظات UDP:
- برای پروتکل‌هایی مثل WireGuard، QUIC، یا DNS ضروری است.
- iptables NAT برای UDP به‌خوبی کار می‌کند اما connection tracking کمتری دارد.
- اگر نیاز به UDP دارید، comment را جداگانه (`auto-forward-5566-udp`) بگذارید تا مدیریت مستقل باشد.
- اضافه کردن UDP به اسکریپت: کافی است `-p tcp` را در هر ۴ جای `add_rules()` با `-p udp` تکرار کنید.
