#!/usr/bin/env bash
set -e

cd services/tasks
go get github.com/redis/go-redis/v9
go mod tidy