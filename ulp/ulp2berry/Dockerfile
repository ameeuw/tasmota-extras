# ESP-IDF version for the LP-core build, pinned (idf:latest is a moving dev
# branch). v5.5 is what the examples' sdkconfig was generated with. The LP
# binary is self-contained; its contract with the firmware's HP-side driver
# (load at LP RAM base, CONFIG_ULP_COPROC_RESERVE_MEM, 16-byte shared cfg at
# the end, linker script, startup) is the same from v5.3.2 to v5.5, so it runs
# on Tasmota built with IDF 5.3.x. IDF 5.3 itself is not usable here: its
# map/header output lacks the LP symbol addresses/array sizes ulp2berry reads.
#   docker build --build-arg IDF_VERSION=v5.5 -t ulp2berry .
ARG IDF_VERSION=v5.5

# ulp2berry.js needs Node >= 14 (liquidjs); the IDF images ship Ubuntu's
# Node 12 without npm, so install the node modules in a Node stage and copy
# node + node_modules over. Bullseye's glibc (2.31) runs on the IDF image.
FROM node:20-bullseye-slim AS node
WORKDIR /opt
COPY package.json package-lock.json ./
RUN npm ci --omit=dev

FROM espressif/idf:${IDF_VERSION}
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /opt/node_modules /opt/node_modules
COPY ulp2berry.js /opt/ulp2berry.js
COPY package.json /opt/package.json
# -r reads the shared templates (ulp2berry.be) next to the script
COPY templates /opt/templates

# Add an alias for ulp2berry to /etc/bash.bashrc which is sourced for all interactive shells
RUN echo 'alias ulp2berry="node /opt/ulp2berry.js /project"' >> /etc/bash.bashrc

ENTRYPOINT [ "/opt/esp/entrypoint.sh" ]
CMD [ "/bin/bash" ]
