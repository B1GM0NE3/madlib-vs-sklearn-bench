# syntax=docker/dockerfile:1.7

# ---- глобальные ARG (до первого FROM) ----
ARG PG_MAJOR=15
ARG DEBIAN_SUITE=bookworm

# =========================================================
# Stage 1: сборка MADlib
# =========================================================
FROM postgres:${PG_MAJOR}-${DEBIAN_SUITE} AS builder

ARG PG_MAJOR
ARG MADLIB_VERSION=2.1.0
ARG MADLIB_SRC_URL=https://archive.apache.org/dist/madlib/2.1.0/apache-madlib-2.1.0-src.tar.gz
ARG MADLIB_SHA256=""
ARG MAKE_JOBS=4
ARG CMAKE_INSTALL_PREFIX=/usr/local/madlib

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential \
      cmake \
      m4 \
      curl \
      ca-certificates \
      postgresql-server-dev-${PG_MAJOR} \
      postgresql-plpython3-${PG_MAJOR} \
      python3-dev \
      python3-pip \
      libboost-dev \
      libboost-random-dev \
      libboost-math-dev \
      libboost-system-dev \
      libeigen3-dev \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp
RUN set -eux; \
    curl -fsSL -o madlib.tar.gz "${MADLIB_SRC_URL}"; \
    if [ -n "${MADLIB_SHA256}" ]; then \
        echo "${MADLIB_SHA256}  madlib.tar.gz" | sha256sum -c -; \
    fi; \
    mkdir -p src && tar xzf madlib.tar.gz -C src --strip-components=1

# --- Патч совместимости с GCC 12 / libstdc++ (Debian bookworm) ---
# MADlib 2.1.0 полагается на косвенные инклюды STL-заголовков,
# которые в современном libstdc++ больше не подтягиваются автоматически.
RUN grep -rl --include='*.hpp' --include='*.cpp' \
        -e 'std::array' /tmp/src/src/ \
    | while read f; do \
        if ! grep -q '^#include <array>' "$f"; then \
          sed -i '1i #include <array>' "$f"; \
        fi; \
      done

RUN set -eux; \
    cmake -S /tmp/src -B /tmp/build \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_CXX_STANDARD=14 \
      -DCMAKE_CXX_FLAGS="-Wno-error" \
      -DCMAKE_INSTALL_PREFIX="${CMAKE_INSTALL_PREFIX}"; \
    cmake --build /tmp/build --parallel "${MAKE_JOBS}"; \
    cmake --install /tmp/build

# =========================================================
# Stage 2: runtime (без компилятора и кэша сборки)
# =========================================================
FROM postgres:${PG_MAJOR}-${DEBIAN_SUITE} AS runtime

ARG PG_MAJOR
ARG MADLIB_VERSION
ARG CMAKE_INSTALL_PREFIX=/usr/local/madlib

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
      postgresql-plpython3-${PG_MAJOR} \
      postgresql-client-${PG_MAJOR} \
      python3 \
      python3-psycopg2 \
      m4 \
 && rm -rf /var/lib/apt/lists/*

# скомпилированное расширение и SQL-скрипты
COPY --from=builder ${CMAKE_INSTALL_PREFIX} ${CMAKE_INSTALL_PREFIX}
COPY --from=builder /usr/lib/postgresql/${PG_MAJOR}/lib/ /usr/lib/postgresql/${PG_MAJOR}/lib/
COPY --from=builder /usr/share/postgresql/${PG_MAJOR}/ /usr/share/postgresql/${PG_MAJOR}/
# runtime-библиотеки Boost (в runtime-стадии нет -dev пакетов)
COPY --from=builder /usr/lib/x86_64-linux-gnu/libboost_*.so* /usr/lib/x86_64-linux-gnu/

RUN ln -sf ${CMAKE_INSTALL_PREFIX}/bin/madpack /usr/local/bin/madpack

COPY docker/init-madlib.sh /usr/local/bin/init-madlib.sh
RUN chmod +x /usr/local/bin/init-madlib.sh

LABEL org.opencontainers.image.title="postgres-madlib" \
      org.opencontainers.image.description="PostgreSQL ${PG_MAJOR} + Apache MADlib ${MADLIB_VERSION} (retired project, pinned)" \
      org.opencontainers.image.version="${MADLIB_VERSION}" \
      org.opencontainers.image.licenses="Apache-2.0"

# Наследуем ENTRYPOINT/CMD официального postgres-образа.
# Установка MADlib в конкретную БД выполняется отдельно: init-madlib.sh