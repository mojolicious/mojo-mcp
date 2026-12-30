use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use Digest::SHA qw(sha256_hex);
use MCP::Client;
use MCP::Server;
use MCP::Skill;
use Mojo::File qw(curfile tempdir);
use Mojo::JSON qw(to_json true);
use Mojo::Util qw(b64_decode encode);

my $dir = curfile->sibling('skills', 'code-review');

my $server = MCP::Server->new;
my $skills = $server->extension('Skills');
$skills->skill(path => $dir, cache_ttl => 60_000);

# Files that would not survive a checkout on every platform
my $tmp   = tempdir;
my $files = $tmp->child('files')->make_path;
$files->child('SKILL.md')->spew("---\r\nname: files\r\ndescription: Special files\r\n---\r\nTest\r\n");
$files->child('empty.txt')->spew('');
$files->child('data.bin')->spew("\x00\xff\xfe");
$files->child('100% a b.json')->spew('{}');
$files->child('.hidden')->spew('hidden');
$files->child('a b')->make_path->child('c')->make_path->child('d.txt')->spew('d');
$skills->skill(path => $files, scopes => ['mcp:files'], meta => {'com.example/foo' => 'bar'});

any '/mcp' => $server->to_action({
  auth => sub ($c) {
    return {scopes => [split / /, $c->req->headers->header('X-Scopes') // '']};
  }
});

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));

sub verify ($entry) {
  for my $resource (@{$entry->{resources}}) {
    my $contents = $client->read_resource($resource->{uri})->{contents}[0];
    my $bytes    = defined $contents->{blob} ? b64_decode($contents->{blob}) : encode('UTF-8', $contents->{text});
    is length $bytes,                  $resource->{size},   "right size for $resource->{uri}";
    is 'sha256:' . sha256_hex($bytes), $resource->{digest}, "right digest for $resource->{uri}";
  }
}

subtest 'Capabilities' => sub {
  my $capabilities = $client->discover->{capabilities};
  is_deeply $capabilities->{extensions}, {'io.modelcontextprotocol/skills' => {directoryRead => true}},
    'extension advertised';
  is_deeply $capabilities->{resources}, {}, 'resources advertised';

  my $server = MCP::Server->new;
  $server->extension('Skills');
  my $client = MCP::Client->new(server => $server);
  is_deeply $client->discover->{capabilities}, {extensions => {}}, 'not advertised without skills';
  my $result = $client->request('skills/list');
  is_deeply $result->{skills}, [], 'no skills';
  is $result->{ttlMs}, 0, 'cache ttl';
};

subtest 'List' => sub {
  my $result = $client->request('skills/list');
  is scalar @{$result->{skills}}, 1,          'scoped skill is hidden';
  is $result->{resultType},       'complete', 'result type';
  is $result->{cacheScope},       'private',  'cache scope';
  is $result->{ttlMs},            60_000,     'cache ttl';

  my $skill = $result->{skills}[0];
  is $skill->{uri}, 'skill://code-review/SKILL.md', 'right URI';
  is_deeply $skill->{frontmatter},
    {
    description => 'Review code: correctness ♥ tests',
    license     => 'MIT',
    metadata    => {version => '1.0'},
    name        => 'code-review'
    },
    'right frontmatter';
  is_deeply [map { $_->{uri} } @{$skill->{resources}}],
    ['skill://code-review/SKILL.md', 'skill://code-review/references/checklist.md'], 'right files';
  is $skill->{_meta}, undef, 'no metadata';
  verify($skill);

  my ($file, $other) = @{$client->list_resources->{resources}};
  is $file->{name},        'code-review',                                 'name of the skill';
  is $file->{description}, 'Review code: correctness ♥ tests',            'description of the skill';
  is $file->{uri},         'skill://code-review/SKILL.md',                'files are resources too';
  is $other->{uri},        'skill://code-review/references/checklist.md', 'right URI';
};

subtest 'Get' => sub {
  my $result = $client->request('skills/get', {uri => 'skill://code-review/SKILL.md'});
  is_deeply $result->{skill}, $client->request('skills/list')->{skills}[0], 'same description';
  is $result->{cacheScope}, 'public', 'cache scope';
  is $result->{ttlMs},      60_000,   'cache ttl';

  eval { $client->request('skills/get', {uri => 'skill://code-review/references/checklist.md'}) };
  like $@, qr/Error -32602: Skill 'skill:\/\/code-review\/references\/checklist.md' not found/, 'right error';
};

subtest 'Read' => sub {
  my $contents = $client->read_resource('skill://code-review/SKILL.md')->{contents}[0];
  is $contents->{mimeType}, 'text/markdown', 'right MIME type';
  like $contents->{text}, qr/^---\r?\nname: code-review\r?\n.*# Code review/s, 'right content';

  for my $path (qw(missing.md ../code-review/SKILL.md %2e%2e/../../skills.t references)) {
    eval { $client->read_resource("skill://code-review/$path") };
    like $@, qr/Error -32602: Resource '.+' not found/, "right error for $path";
  }
};

subtest 'Directory' => sub {
  my $result = $client->request('resources/directory/read', {uri => 'skill://code-review'});
  is $result->{cacheScope}, 'public', 'cache scope';
  is $result->{ttlMs},      60_000,   'cache ttl';
  is_deeply $result->{resources},
    [
    {
      uri         => 'skill://code-review/SKILL.md',
      name        => 'code-review',
      description => 'Review code: correctness ♥ tests',
      mimeType    => 'text/markdown',
      size        => -s $dir->child('SKILL.md')
    },
    {uri => 'skill://code-review/references', name => 'references', mimeType => 'inode/directory'}
    ],
    'direct children';

  my $checklist = $dir->child('references', 'checklist.md');
  is_deeply $client->request('resources/directory/read', {uri => 'skill://code-review/references'})->{resources},
    [{
    uri      => 'skill://code-review/references/checklist.md',
    name     => 'checklist.md',
    mimeType => 'text/markdown',
    size     => -s $checklist
    }],
    'subdirectory';

  my @invalid = map {"skill://code-review$_"} qw(/ /SKILL.md /missing /ref /references/ /references/.. s);
  for my $uri (@invalid, '', 'skill:', 'skill:/', 'skill://', 'skill://code', 'file:///') {
    eval { $client->request('resources/directory/read', {uri => $uri}) };
    like $@, qr/Error -32602: Directory '\Q$uri\E' not found/, qq{right error for "$uri"};
  }

  eval { $client->request('resources/directory/read', {uri => 'skill://files'}) };
  like $@, qr/Error -32003: Insufficient scope/, 'right error';
};

subtest 'Scopes and special files' => sub {
  eval { $client->request('skills/get', {uri => 'skill://files/SKILL.md'}) };
  like $@, qr/Error -32003: Insufficient scope/, 'right error';
  eval { $client->read_resource('skill://files/SKILL.md') };
  like $@, qr/Error -32003: Insufficient scope/, 'right error';

  $client->transport->headers({'X-Scopes' => 'mcp:files'});
  is scalar @{$client->request('skills/list')->{skills}}, 2, 'both skills are listed';
  my $result = $client->request('skills/get', {uri => 'skill://files/SKILL.md'});
  is $result->{cacheScope}, 'private', 'cache scope';
  is_deeply $result->{skill}{_meta},       {'com.example/foo' => 'bar'},                      'metadata';
  is_deeply $result->{skill}{frontmatter}, {name => 'files', description => 'Special files'}, 'right frontmatter';
  is_deeply [map { $_->{uri} } @{$result->{skill}{resources}}],
    [
    'skill://files/100%25%20a%20b.json', 'skill://files/SKILL.md',
    'skill://files/a%20b/c/d.txt',       'skill://files/data.bin',
    'skill://files/empty.txt'
    ],
    'right files';
  verify($result->{skill});

  is $client->read_resource('skill://files/data.bin')->{contents}[0]{mimeType}, 'application/octet-stream',
    'right MIME type';
  $result = $client->request('resources/directory/read', {uri => 'skill://files'});
  is $result->{cacheScope}, 'private', 'cache scope';
  is_deeply [map { $_->{name} } @{$result->{resources}}], ['100% a b.json', 'files', 'a b', 'data.bin', 'empty.txt'],
    'right names';
  $result = $client->request('resources/directory/read', {uri => 'skill://files/a%20b'});
  is $result->{resources}[0]{uri}, 'skill://files/a%20b/c', 'nested directory';

  is_deeply $server->oauth_metadata->{scopes_supported}, ['mcp:files'], 'scopes supported';
};

subtest 'Snapshot' => sub {
  my $get    = sub { $client->request('skills/get', {uri => 'skill://files/SKILL.md'})->{skill} };
  my $before = $get->();
  $files->child('empty.txt')->spew('changed');
  is_deeply $get->(), $before, 'nothing has changed';
  verify($before);
};

subtest 'Per-caller skills' => sub {
  my $cb = $server->on(
    resources => sub ($server, $resources, $context) {
      @$resources = grep { $_->uri !~ m!^skill://files/! } @$resources;
    }
  );
  is_deeply [map { $_->{frontmatter}{name} } @{$client->request('skills/list')->{skills}}], ['code-review'],
    'skill is hidden';
  eval { $client->read_resource('skill://files/SKILL.md') };
  like $@, qr/Error -32602: Resource 'skill:\/\/files\/SKILL.md' not found/, 'right error';
  eval { $client->request('skills/get', {uri => 'skill://files/SKILL.md'}) };
  like $@, qr/Error -32602: Skill 'skill:\/\/files\/SKILL.md' not found/, 'right error';
  eval { $client->request('resources/directory/read', {uri => 'skill://files'}) };
  like $@, qr/Error -32602: Directory 'skill:\/\/files' not found/, 'right error';
  $server->unsubscribe(resources => $cb);
};

subtest 'Cache scope' => sub {
  my $server = MCP::Server->new;
  $server->extension('Skills')->skill(path => $dir, cache_ttl => 5);
  my $client = MCP::Client->new(server => $server);
  my $result = $client->request('skills/list');
  is $result->{cacheScope}, 'public', 'same for everybody';
  is $result->{ttlMs},      5,        'cache ttl';
  $server->on(resources => sub { });
  is $client->request('skills/list')->{cacheScope}, 'private', 'could be different for every caller';
};

subtest 'Invalid skills' => sub {
  my $error = sub ($name, $content = undef) {
    my $dir = $tmp->child('invalid', $name)->remove_tree->make_path;
    $dir->child('SKILL.md')->spew($content, 'UTF-8') if defined $content;
    return eval { MCP::Skill->new(path => $dir)->load; 1 } ? '' : $@;
  };

  like $error->('foo'), qr/has no SKILL\.md file/, 'no file';
  like $error->('foo', "Test\n"),                                   qr/Missing frontmatter/, 'no frontmatter';
  like $error->('foo', "---\nname: foo\n---\n"),                    qr/has no description/,  'no description';
  like $error->('foo', "---\ndescription: foo\n---\n"),             qr/has no name/,         'no name';
  like $error->('foo', "---\nname: Foo\ndescription: foo\n---\n"),  qr/has an invalid name/, 'invalid name';
  like $error->('foo', "---\nname: bar\ndescription: foo\n---\n"),  qr/is not named like its directory/, 'wrong name';
  like $error->('foo', "---\nname: foo\ndescription: a: b\n---\n"), qr/Invalid frontmatter/,             'invalid YAML';

  my $large = $tmp->child('large')->make_path;
  $large->child("$_.txt")->spew('') for 1 .. 513;
  eval { MCP::Skill->new(path => $large)->load };
  like $@, qr/has more than 512 files/, 'too many files';
};

subtest 'Frontmatter' => sub {
  my $value = sub ($yaml) {
    my $dir = $tmp->child('yaml')->remove_tree->make_path;
    $dir->child('SKILL.md')->spew("---\nname: yaml\ndescription: Test\n$yaml\n---\n", 'UTF-8');
    return eval { MCP::Skill->new(path => $dir)->load->frontmatter->{value} } // $@;
  };

  is $value->('value: 1.2.3'),                     '1.2.3',         'version';
  is $value->('value: "1.0"'),                     '1.0',           'quoted number';
  is $value->("value: >\n  a\n  b\n\n  c\n    d"), "a b\nc\n  d\n", 'folded';
  is $value->("value: |\n  a\n\n    b"),           "a\n\n  b\n",    'literal';
  is_deeply $value->('value: [a, "b"]'), ['a', 'b'], 'list';
  is_deeply $value->('value: {a: null}'), {a => undef}, 'map';

  # Types have to survive on the way to the client
  is to_json($value->('value: [5, "5", true, "true", yes]')), '[5,"5",true,"true","yes"]', 'JSON types';
};

done_testing;
