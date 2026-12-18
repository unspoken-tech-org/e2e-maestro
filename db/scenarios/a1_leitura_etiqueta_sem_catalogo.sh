#!/usr/bin/env bash
# a1_leitura_etiqueta.sh sem o purificador no catálogo nem os aparelhos dele: a leitura
# não casa tipo, marca nem modelo (Criar novo, dica do tipo, busca ao focar).
set -euo pipefail
A1_CATALOG=0 exec bash "$(dirname "$0")/a1_leitura_etiqueta.sh"
