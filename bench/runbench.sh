#!/bin/bash
cd /home/user/devpost/hybridai/bench
export MESA_VK_DEVICE_SELECT='10de:2504!'
node bench.mjs label img/synth label_nano.json > label_run.log 2> label_run.err
node bench.mjs inspect img/commons inspect_nano.json > inspect_run.log 2> inspect_run.err
echo DONE >> inspect_run.log
