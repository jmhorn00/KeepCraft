#!/usr/bin/env bash
# Notify target: webhook. Called by kc_notify with KC_EVENT, KC_LEVEL, KC_MESSAGE and the ops config
# in the environment. See ops/ops.secrets.env.example for the settings it reads.
exec "${KC_PYTHON:-python3}" "$(dirname "${BASH_SOURCE[0]}")/../kc.py" notify webhook
