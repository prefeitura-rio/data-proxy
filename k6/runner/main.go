package main

import (
	_ "github.com/grafana/xk6-kubernetes"
	k6cmd "go.k6.io/k6/v2/cmd"
)

func main() {
	k6cmd.Execute()
}
