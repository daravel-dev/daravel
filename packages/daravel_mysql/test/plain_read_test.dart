import 'package:daravel_mysql/src/mysql_plain_read.dart';
import 'package:test/test.dart';

/// Which texts may share a connection. `plain_read_live_test.dart` holds the
/// same against servers.
void main() {
  test('what the query builder makes of a plain read is plain', () {
    for (final sql in [
      'select * from `users` where `id` = ? limit 1',
      'select `a`, `b` as `c` from `t` where `a` in (?, ?) and `b` like ?',
      'select `t`.*, `p`.`name` from `t` inner join `p` on `t`.`id` = `p`.`id`',
      'select * from `t` left join `u` as `x` on `x`.`a` = `t`.`a` '
          'where `t`.`a` is not null order by `t`.`a` desc limit 10 offset 20',
      'select count(*) as aggregate from `t`',
      'select distinct `a` from `t` where not exists (select 1 from `u`)',
      '(select * from `t`) union all (select * from `u`) limit 5',
      'select exists(select * from `t` where `a` = ?) as `exists`',
      'select json_unquote(json_extract(`a`, \'\$."b"\')) from `t`',
      'select * from `t` where `a` between ? and ? and (`b` = ? or `c` <=> ?)',
      'select a, sum(b) from t group by a having sum(b) > ? order by a asc',
      "select case when a = 1 then 'x' else 'it''s' end as k from t",
      'select a div 2, -1, a->\'\$.x\', 1.5 from t where date(`c`) >= ?',
      'select t.a, t.b from t where t.c = ? and a =-1',
      'select `for` from `t` where `t`.`into` = -1 limit 5, 10',
    ]) {
      expect(isPlainRead(sql), isTrue, reason: sql);
    }
  });

  test('what may do more, or mean something else elsewhere, is not', () {
    for (final sql in [
      '',
      'select',
      'update t set a = 1',
      'with x as (select 1) select * from x',
      'select * from t for update',
      'select * from t for share',
      'select * from t lock in share mode',
      'select * from t limit 1 for update',
      'select 1.for update',
      'select a into @x from t',
      'select @x := 5',
      'select @x',
      'select sql_calc_found_rows * from t',
      'select * from t procedure analyse()',
      'select 1; delete from t',
      // Functions: unknown ones, one's own, and in the name of a built-in one.
      'select sleep(1)',
      'select get_lock(?, 1)',
      'select last_insert_id()',
      'select mine(a) from t',
      'select count (1) from t',
      'select `count`(1)',
      'select db.count(1)',
      'select db. count(1)',
      'select json_value(a) from t',
      // The next number of a sequence, on MariaDB with sql_mode=ORACLE.
      'select s.nextval, ? as a',
      'select `d`.`s`.`NEXTVAL`',
      // What a comment holds may run.
      'select /*! get_lock(1, 1), */ 1',
      'select 1 /* a */',
      'select 1 -- a',
      'select 1 # a',
      'select 5--1',
      // sql_mode decides about these.
      'select "a"',
      r"select 'a\' , get_lock(1, 1), '",
      r"select '\\'",
      "select n'a'",
      "select _utf8mb4'a'",
      "select t._utf8mb4'a' from t",
      "select 'a'.b from t",
      'select (a).b from t',
      "select date '2026-01-01'",
      'select 1e5',
      'select 0x41',
      'select .5from t',
      'select a b from t',
      'select ?a',
      'select `a``b`',
      'select é',
      'select 1)',
      'select (1',
    ]) {
      expect(isPlainRead(sql), isFalse, reason: sql);
    }
  });
}
