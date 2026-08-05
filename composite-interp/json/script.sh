#!/bin/sh

export DOTNET_PerfMapEnabled=1
export DOTNET_PerfMapStubGranularity=2
#export DOTNET_EnableWriteXorExecute=0

perf record -k 1 -g --call-graph fp --user-regs=x24 ./json
