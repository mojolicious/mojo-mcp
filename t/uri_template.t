use Mojo::Base -strict, -signatures;

use Test::More;

use MCP::URITemplate;

subtest 'Values' => sub {
  is_deeply args('file:///{path}',     'file:///a.txt'), {path => 'a.txt'}, 'simple';
  is_deeply args('file:///{path}',     'file:///a/b.txt'), undef, 'no slashes';
  is_deeply args('file:///{+path}',    'file:///a/b.txt'), {path  => 'a/b.txt'},         'reserved';
  is_deeply args('db://{table}/{id}',  'db://us%20ers/7'), {table => 'us ers', id => 7}, 'two values';
  is_deeply args('db://{table}/{id}',  'db://users/'), undef, 'missing value';
  is_deeply args('db://{table}/{id}',  'db://%E2%99%A5/7'), {table => '♥', id => 7}, 'encoded Unicode';
  is_deeply args('db://{table}/{id}',  'db://♥/7'),         {table => '♥', id => 7}, 'plain Unicode';
  is_deeply args('file:///{path}',     'file:///%ff'),   undef, 'invalid UTF-8';
  is_deeply args('file:///{path}.txt', 'file:///aXtxt'), undef, 'literals are quoted';
  is_deeply args('file:///fixed',      'file:///fixed'), {},              'no expressions';
  is_deeply args('file:///{path}',     "file:///a\n"),   {path => "a\n"}, 'newline is not ignored';

  is_deeply args('geo:{lat,long}', 'geo:1,2'),       {lat => 1, long => 2},         'multiple values';
  is_deeply args('x://{+a,b}', 'x://1/2,3'),         {a => '1/2', b => 3},          'multiple reserved values';
  is_deeply args('x://doc{#part}', 'x://doc#a/b'),   {part => 'a/b'},               'fragment';
  is_deeply args('x://{name}{.ext}', 'x://a.b.txt'), {name => 'a.b', ext => 'txt'}, 'label';
  is_deeply args('x://root{/a,b}', 'x://root/1/2'),  {a => 1, b => 2},              'path segments';
  is_deeply args('x://root{/a,b}', 'x://root/1'), undef, 'missing path segment';
  is_deeply args('x://doc{;v,lang}', 'x://doc;lang=en;v'), {lang => 'en', v => ''}, 'path parameters';
};

subtest 'Query' => sub {
  is_deeply args('x://s{?q,lang}', 'x://s?q=a%26b%20c&lang=de'), {q => 'a&b c', lang => 'de'}, 'all values';
  is_deeply args('x://s{?q,lang}', 'x://s?lang=de&q=1'),         {q => 1, lang => 'de'},       'different order';
  is_deeply args('x://s{?q,lang}', 'x://s?q='),                  {q => ''},                    'empty value';
  is_deeply args('x://s{?q,lang}', 'x://s'),                     {},                           'no values';
  is_deeply args('x://s{?q}',     'x://s?q=1&other=2'), undef, 'unknown value';
  is_deeply args('x://s{?q}',     'x://s?q=%ff'),       undef, 'invalid UTF-8';
  is_deeply args('x://s?v=1{&q}', 'x://s?v=1&q=2'), {q => 2},         'continuation';
  is_deeply args('x://s{?q}{&p}', 'x://s?q=1&p=2'), {q => 1, p => 2}, 'query and continuation';
};

subtest 'Unsupported expressions' => sub {
  for my $expression ('{q:3}', '{?q*}', '{!q}', '{}', '{q', 'q}') {
    eval { MCP::URITemplate->new("search://docs$expression") };
    like $@, qr/Unsupported URI template expression ".*\Q$expression\E"/, "right error for $expression";
  }
};

subtest 'Reuse' => sub {
  my $template = MCP::URITemplate->new('a://{id}');
  is $template->template, 'a://{id}', 'right template';
  is_deeply $template->match('a://1'),                      {id   => 1}, 'match';
  is_deeply $template->match('a://2'),                      {id   => 2}, 'match again';
  is_deeply $template->parse('b://{name}')->match('b://3'), {name => 3}, 'new template';
  is $template->match('a://1'), undef, 'old template is gone';
  is_deeply(MCP::URITemplate->new->match(''), {}, 'empty template');
};

done_testing;

sub args ($template, $uri) { return MCP::URITemplate->new($template)->match($uri) }
