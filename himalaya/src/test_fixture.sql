PRAGMA journal_mode=WAL;
PRAGMA user_version=1;
CREATE TABLE store_meta(id INTEGER PRIMARY KEY,store_id TEXT,incarnation INTEGER,format TEXT,format_version TEXT,version INTEGER,produce_version INTEGER,hash_algo TEXT);
INSERT INTO store_meta VALUES(1,'0123456789abcdef0123456789abcdef',1,'pimdir','storage-v1',1,1,'blake3');
CREATE TABLE collections(id TEXT PRIMARY KEY,account TEXT,kind TEXT,name TEXT,role TEXT);
INSERT INTO collections VALUES('a/imap/INBOX','a','message/rfc822','INBOX','inbox'),('a/imap/Trash','a','message/rfc822','Trash','trash'),('a/imap/Sent','a','message/rfc822','Sent','sent'),('a/imap/Drafts','a','message/rfc822','Drafts','drafts'),('b/msgraph-mail/Inbox','b','message/rfc822','Inbox','inbox');
CREATE TABLE sources(collection TEXT,source TEXT);
INSERT INTO sources SELECT id,'a/imap' FROM collections WHERE account='a';
CREATE TABLE capabilities(account TEXT,source TEXT,collection TEXT,capability TEXT,support TEXT,detail TEXT);
INSERT INTO capabilities(account,source,capability,support) VALUES
 ('a','a/imap','mail.message.add','full'),('a','a/imap','mail.message.remove','full'),('a','a/imap','mail.message.move','full'),('a','a/imap','mail.message.copy','full'),('a','a/imap','mail.flags.seen','full'),('a','a/imap','mail.flags.flagged','full'),('a','a/imap','mail.flags.draft','full'),('a','a/imap','mail.flags.keywords','full'),('a','a/imap','mail.submit','full'),('a','a/imap','mail.submit.copy','full');
CREATE TABLE performers(account TEXT,capability TEXT,source TEXT);
CREATE TABLE objects(id INTEGER PRIMARY KEY AUTOINCREMENT,hash TEXT UNIQUE,size INTEGER,refcount INTEGER NOT NULL CHECK(refcount>=0));
CREATE TABLE items(id INTEGER PRIMARY KEY,collection TEXT,seq INTEGER,link_id TEXT,deleted INTEGER,marks INTEGER,keywords TEXT,object INTEGER,flags_known INTEGER DEFAULT 1);
INSERT INTO items VALUES(1,'a/imap/INBOX',1,'one@test',0,0,'',NULL,1),(2,'a/imap/INBOX',2,'two@test',0,0,'',NULL,1),(3,'b/msgraph-mail/Inbox',3,'other@test',0,0,'',NULL,1),(4,'a/imap/Trash',4,'trash@test',0,1,'',NULL,1);
CREATE TABLE bindings(item INTEGER,collection TEXT,source TEXT,handle TEXT,base_present INTEGER,refusal TEXT,refused_at TEXT);
INSERT INTO bindings VALUES(1,'a/imap/INBOX','a/imap','1',1,NULL,NULL),(2,'a/imap/INBOX','a/imap','2',1,NULL,NULL),(4,'a/imap/Trash','a/imap','4',1,NULL,NULL);
CREATE TABLE summary(item INTEGER,title TEXT,sender TEXT,sender_name TEXT,date TEXT,size INTEGER,attachment INTEGER,uid TEXT);
INSERT INTO summary VALUES(1,'First','a@test','A','2026-01-01T00:00:00Z',0,0,'one@test');
CREATE TABLE queue(id INTEGER PRIMARY KEY AUTOINCREMENT,created_at TEXT,producer TEXT,collection TEXT REFERENCES collections(id),action TEXT,payload TEXT,target_collection TEXT,object INTEGER REFERENCES objects(id),attempts INTEGER DEFAULT 0,error TEXT);

CREATE TABLE receipts(id INTEGER PRIMARY KEY,applied_at TEXT,collection TEXT,seq INTEGER);
