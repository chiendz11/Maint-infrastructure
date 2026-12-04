# Edge Sensor Simulator với MQTT mTLS

Sensor ngoài cụm kết nối EMQX qua `mqtt.maintai.localhost:8883` (NodePort 30883).
Sensor kiểm CA và tên server. EMQX xác thực chứng chỉ client và cấp quyền MQTT
theo CN `maintai-edge-gateway`. CA cho đăng nhập Keycloak được mount riêng.
Profile này đặt `SIM_MQTT_PUBLISH_STATUS=false` để bỏ Last Will và thông báo
ONLINE/OFFLINE trên `controller/status`. Edge vẫn publish telemetry QoS 1.

Từ root infrastructure, sau khi Certificate local đã Ready:

```bash
.venv/bin/python -m localdev export-edge-certs
export MAINTAI_EDGE_UID="$(id -u)" MAINTAI_EDGE_GID="$(id -g)"
export MAINTAI_SENSOR_IMAGE="$(jq -r '.image' local/.local/receipts/sensor.json)"
docker compose -f local/edge-simulator/docker-compose.yml up -d
```

Helper chỉ dùng kubeconfig local đã xác thực. Nó lưu key quyền `0600`, bên trong
thư mục `local/.local/tls/edge-mqtt` quyền `0700`. Compose chạy dưới UID/GID đã
xuất cert, nên có thể mở key qua mount read-only. Sau khi xuất lại cert, restart
container để nạp cặp cert/key mới.

Chỉ chạy một simulator cho cùng tập machine IDs. Đưa các máy trong Sensor của
cluster về PAUSED trước khi Resume phiên Edge. State Edge được lưu tại
`local/.local/state/edge-simulator`. Nếu đã dùng named volume `edge_sensor_state`,
dừng phiên cũ rồi chuyển nguyên state từ volume đó sang thư mục riêng và cấp đúng
quyền cho UID chạy Compose trước khi bật lại cùng machine IDs. Giữ volume cũ để
đối chiếu và phục hồi.

Để kết thúc, đưa máy Edge về PAUSED rồi chạy
`docker compose -f local/edge-simulator/docker-compose.yml down`.
