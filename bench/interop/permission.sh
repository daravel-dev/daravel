#!/usr/bin/env bash
# Laravel 12 with spatie/laravel-permission and Daravel with
# daravel_permission on one SQLite database (Linux and Docker): Spatie's
# migration creates the tables, roles and permissions given and taken away by
# either are seen by the other.
#
#   bash bench/interop/permission.sh
set -uo pipefail

WORK=${WORK:-$HOME/daravel-bench}
REPO=$(cd "$(dirname "$0")/../.." && pwd)

# Made here, or Docker makes it as root and the mkdir below fails.
mkdir -p "$WORK"
docker run --rm -v "$WORK:/w" dart:stable rm -rf /w/src /w/permission >/dev/null
mkdir -p "$WORK/src" "$WORK/pub-cache" "$WORK/permission"
tar -C "$REPO" --exclude=.git --exclude=.dart_tool --exclude=build \
  --exclude='docs/reviews' --exclude='docs/external-reviews' -cf - . |
  tar -C "$WORK/src" -xf -

timeout 600 docker run --rm --network host -v "$WORK/src:/src" \
  -v "$WORK/pub-cache:/root/.pub-cache" -w /src dart:stable sh -c \
  'dart pub get && cd bench && dart build cli -t bin/permission_interop.dart -o build/permission' \
  >"$WORK/permission/build.txt" 2>&1 || {
  echo "Could not build bench/bin/permission_interop.dart"
  tail -5 "$WORK/permission/build.txt"
  exit 1
}

docker build --network=host -q -t daravel-bench-laravel "$REPO/bench/laravel" >/dev/null
docker build --network=host -q -t daravel-interop-laravel-permission - >/dev/null <<'DOCKER'
FROM daravel-bench-laravel
RUN composer require spatie/laravel-permission:^6.0 --no-interaction -q \
 && php artisan vendor:publish --provider="Spatie\Permission\PermissionServiceProvider" -q \
 && php -r '$f = "app/Models/User.php"; file_put_contents($f, str_replace("class User extends Authenticatable\n{", "class User extends Authenticatable\n{\n    use \Spatie\Permission\Traits\HasRoles;\n", file_get_contents($f)));'
DOCKER

# One cache too: Spatie keeps its list of roles and permissions there.
DB=(-e DB_CONNECTION=sqlite -e DB_DATABASE=/shared/app.sqlite -e CACHE_STORE=database -e CACHE_PREFIX=shop_)
laravel() { # php code
  docker run --rm -v "$WORK/permission:/shared" --entrypoint php "${DB[@]}" \
    daravel-interop-laravel-permission artisan tinker --execute="$1" 2>&1 | grep -v '^$' | tail -1
}
daravel() { # step user-id
  docker run --rm -v "$WORK/permission:/shared" -v "$WORK/src:/src:ro" \
    -w /src/bench "${DB[@]}" dart:stable \
    build/permission/bundle/bin/permission_interop "$1" "$2" 2>&1 | tail -1
}

status=0
check() { # name expected actual
  if [[ "$3" == *"$2"* ]]; then echo "PASS $1"; else echo "FAIL $1: expected [$2] in [$3]"; status=1; fi
}

echo "== Laravel migrates (Spatie's own migration) and assigns a role"
docker run --rm -v "$WORK/permission:/shared" --entrypoint sh "${DB[@]}" \
  daravel-interop-laravel-permission -c 'touch /shared/app.sqlite && php artisan migrate --force -q' >/dev/null
id=$(laravel '$u = App\Models\User::create(["name" => "Ana", "email" => "ana@example.com", "password" => "x"]);
  $r = Spatie\Permission\Models\Role::create(["name" => "writer"]);
  Spatie\Permission\Models\Permission::create(["name" => "posts.edit"]);
  $r->givePermissionTo("posts.edit"); $u->assignRole("writer"); echo $u->id;')

echo "== Daravel reads Laravel's roles and permissions"
check "role and permission via role" "writer=true edit=true publish=false" "$(daravel check "$id")"

echo "== Daravel grants; Laravel sees it"
check "Daravel granted" "granted" "$(daravel grant "$id")"
check "Laravel reads Daravel's role and permission" '[true,true,["editor","writer"]]' \
  "$(laravel '$u = App\Models\User::find('"$id"'); echo json_encode([$u->hasRole("editor"), $u->can("posts.publish"), $u->getRoleNames()->sort()->values()]);')"
check "Daravel reads it back" "writer=true edit=true publish=true" "$(daravel check "$id")"

echo "== A permission of the user's own (model_has_permissions)"
check "Daravel gives one" "given" "$(daravel direct "$id")"
check "Laravel reads it" '[true,["posts.delete"]]' \
  "$(laravel '$u = App\Models\User::find('"$id"'); echo json_encode([$u->can("posts.delete"), $u->getDirectPermissions()->pluck("name")]);')"
laravel '$u = App\Models\User::find('"$id"'); $u->revokePermissionTo("posts.delete"); $u->givePermissionTo("posts.edit"); echo "done";' >/dev/null
check "Laravel takes it and gives another" "delete=false edit=true" "$(daravel has-direct "$id")"

echo "== Taken away"
check "Daravel takes the role Laravel gave" "taken" "$(daravel take "$id")"
check "Laravel sees it gone" '[false,["editor"]]' \
  "$(laravel '$u = App\Models\User::find('"$id"'); echo json_encode([$u->hasRole("writer"), $u->getRoleNames()]);')"
laravel '$u = App\Models\User::find('"$id"'); $u->assignRole("writer"); Spatie\Permission\Models\Role::findByName("writer")->revokePermissionTo("posts.edit"); $u->revokePermissionTo("posts.edit"); echo "done";' >/dev/null
check "Daravel sees what Laravel took from a role" "writer=true edit=false publish=true" "$(daravel check "$id")"
check "Daravel deletes a role" "deleted" "$(daravel delete-role "$id")"
check "Laravel has neither the role nor its permission" '[["writer"],false,0]' \
  "$(laravel '$u = App\Models\User::find('"$id"'); echo json_encode([$u->getRoleNames(), $u->can("posts.publish"), DB::table("model_has_roles")->whereNotIn("role_id", DB::table("roles")->select("id"))->count()]);')"

[ $status -eq 0 ] && echo "All permission interop checks passed." || echo "Some permission interop checks failed."
exit $status
