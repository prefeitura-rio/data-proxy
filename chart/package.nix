{
  utils,
  curl,
  kubectl,
  minijinja,
  nushell,
  postgresql_18,
  rclone,
}:
utils.mkImage {
  name = "data-proxy-jobs";
  uid = 1000;
  user = "nushell";
  packages = [
    curl
    kubectl
    minijinja
    nushell
    postgresql_18
    rclone
  ];
}
