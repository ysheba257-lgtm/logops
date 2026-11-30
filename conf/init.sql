-- 仅在 db_data 卷为空（首次启动）时由 MySQL 镜像执行，
-- 执行时已自动 USE ${MYSQL_DATABASE}，所以这里不写库名。
CREATE TABLE IF NOT EXISTS visits (
    id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    path        VARCHAR(255)    NOT NULL,
    client_ip   VARCHAR(45)     NOT NULL DEFAULT '',
    user_agent  VARCHAR(255)    NOT NULL DEFAULT '',
    created_at  TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_created_at (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
