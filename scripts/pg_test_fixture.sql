-- T14 PostgreSQL CI fixture schema (dedicated ephemeral test databases only; never run on production).
-- Applied by CI as schema owner before tests; Core/App tests are read-only.
CREATE TABLE IF NOT EXISTS movies (
  id varchar(32) PRIMARY KEY, number varchar(64), number_norm varchar(64), number_letter varchar(8),
  title varchar(255), origin_title varchar(255), release_date varchar(20), year bigint,
  score double precision, duration bigint, magnets_count bigint DEFAULT 0, want_watch_count bigint DEFAULT 0,
  cover_url text, has_cnsub boolean DEFAULT false, can_play boolean DEFAULT false,
  maker_id varchar(32), maker_name varchar(128), series_id varchar(32), director_id varchar(32), publisher_id varchar(32)
);
CREATE TABLE IF NOT EXISTS rankings_top250 (section varchar(32), year integer, "rank" integer, number varchar(64), movie_id varchar(32) PRIMARY KEY);
CREATE TABLE IF NOT EXISTS actors (id varchar(32) PRIMARY KEY, name varchar(190), name_zht varchar(190), gender integer DEFAULT 0, videos_count bigint DEFAULT 0, avatar_url text, merged_into varchar(32));
CREATE TABLE IF NOT EXISTS movie_actors (movie_id varchar(32), actor_id varchar(32), actor_name varchar(190), release_date varchar(20), PRIMARY KEY(movie_id, actor_id));
CREATE TABLE IF NOT EXISTS movie_tags (movie_id varchar(32), tag_id varchar(32), tag_name varchar(128), release_date varchar(20), PRIMARY KEY(movie_id, tag_id));
CREATE TABLE IF NOT EXISTS tag_names (id varchar(32) PRIMARY KEY, name varchar(128));
CREATE TABLE IF NOT EXISTS threads (tid bigint PRIMARY KEY, title varchar(255), cat_name varchar(128), board varchar(128), board_name varchar(128), "type" varchar(64), post_date timestamp, last_checked timestamp, magnet_count bigint DEFAULT 0);
CREATE TABLE IF NOT EXISTS facet_board (board varchar(128), board_name varchar(128), c bigint);
CREATE TABLE IF NOT EXISTS facet_cat (cat_name varchar(128), c bigint);
CREATE TABLE IF NOT EXISTS facet_board_type (board_name varchar(128), "type" varchar(64), c bigint);
CREATE TABLE IF NOT EXISTS forum_stats (k varchar(64), c bigint);
CREATE TABLE IF NOT EXISTS img_download_recipe (host varchar(255), recipe_version integer, recipe_json text);
TRUNCATE movies, rankings_top250, actors, movie_actors, movie_tags, tag_names, threads, facet_board, facet_cat, facet_board_type, forum_stats, img_download_recipe;
INSERT INTO movies(id, number, number_norm, number_letter, title, origin_title, release_date, year, score, duration, magnets_count, want_watch_count, cover_url, has_cnsub, can_play, maker_id, maker_name)
VALUES ('sm01','S001','S001','S','冒烟影片 S001','Smoke S001','2026-11-01',2026,8.8,120,2,66,'https://example.invalid/covers/sm01.jpg',true,false,'smk','冒烟片商');
INSERT INTO rankings_top250(section,year,"rank",number,movie_id) VALUES ('default',2026,1,'S001','sm01');
INSERT INTO actors(id,name,gender,videos_count) VALUES ('sa1','冒烟女优',0,1);
INSERT INTO movie_actors(movie_id,actor_id,actor_name) VALUES ('sm01','sa1','冒烟女优');
INSERT INTO movie_tags(movie_id,tag_id,tag_name) VALUES ('sm01','st1','冒烟标签');
INSERT INTO tag_names(id,name) VALUES ('st1','冒烟标签');
INSERT INTO threads(tid,title,cat_name,board,board_name,"type",post_date,magnet_count) VALUES (1001,'冒烟帖子 S001','冒烟版','tc','冒烟子版','普通帖','2026-11-01 10:00:00',1);
INSERT INTO facet_board VALUES ('tc','冒烟子版',1);
INSERT INTO facet_cat VALUES ('冒烟版',1);
INSERT INTO facet_board_type VALUES ('冒烟子版','普通帖',1);
INSERT INTO forum_stats VALUES ('threads',1),('magnets',1);
INSERT INTO img_download_recipe VALUES ('img.example.invalid',0,'{"status":"dead"}');
