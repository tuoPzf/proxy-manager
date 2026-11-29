[.inbounds[] | select(.tag=="pm-health-socks")] | select(length==1) | .[0]
| select(.listen=="127.0.0.1" and .protocol=="socks" and .settings.auth=="noauth" and .settings.udp==false)
| .port | select(type=="number" and floor==. and .>=1 and .<=65535)
