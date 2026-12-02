# A container with Guile 3.0 and gano installed; it starts a shell.
#
#   docker build -t gano .
#   docker run -it --rm -v "$PWD:/work" gano

FROM ubuntu:24.04 AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends guile-3.0 guile-3.0-dev make pkg-config \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
RUN make clean && make && make check && make install DESTDIR=/stage

FROM ubuntu:24.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends guile-3.0 \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /stage/ /
ENV LANG=C.UTF-8 TERM=xterm-256color
WORKDIR /work
CMD ["/bin/bash"]
