use Mojo::Base -strict, -signatures;
use utf8;

use Test::More;
use MCP::Server::Context;
use MCP::Tool;
use Mojo::ByteStream;
use Mojo::Collection;
use Mojo::JSON qw(false true);
use Mojo::Promise;

subtest 'Default input schema' => sub {
  my $tool = MCP::Tool->new;

  is $tool->validate_input({}),    1, 'empty object is valid';
  is $tool->validate_input(undef), 0, 'undefined arguments are invalid';
};

subtest 'Required properties' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']});

  is $tool->validate_input({msg => 'hello'}), 1, 'required string is valid';
  is $tool->validate_input({}),               0, 'missing required property is invalid';
  is $tool->validate_input({msg => 23}),      0, 'wrong property type is invalid';
};

subtest 'Additional properties' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {type => 'string'}}, additionalProperties => false});

  is $tool->validate_input({msg => 'hello'}),             1, 'known property is valid';
  is $tool->validate_input({msg => 'hello', extra => 1}), 0, 'unknown property is invalid';
};

subtest 'Default dialect is JSON Schema 2020-12' => sub {
  my $tool
    = MCP::Tool->new(
    input_schema => {type => 'object', properties => {pair => {type => 'array', prefixItems => [{type => 'integer'}]}}}
    );

  is $tool->validate_input({pair => [23, 'whatever']}), 1, 'prefixItems satisfied';
  is $tool->validate_input({pair => ['nope']}),         0, 'prefixItems violated';

  my $dependent = MCP::Tool->new(input_schema => {type => 'object', dependentRequired => {a => ['b']}});
  is $dependent->validate_input({a => 1, b => 2}), 1, 'dependentRequired satisfied';
  is $dependent->validate_input({a => 1}),         0, 'dependentRequired violated';
};

subtest 'Explicit dialect' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {
      '$schema'  => 'http://json-schema.org/draft-07/schema#',
      type       => 'object',
      properties => {pair => {type => 'array', prefixItems => [{type => 'integer'}]}}
    }
  );

  is $tool->validate_input({pair => ['nope']}), 1, 'prefixItems is not a draft-07 keyword';
};

subtest 'Unsupported dialect' => sub {
  my $tool = MCP::Tool->new(input_schema => {'$schema' => 'https://json-schema.org/draft/2077-01/schema'});

  eval { $tool->validate_input({}) };
  like $@, qr/Unsupported JSON Schema dialect/, 'unsupported dialect';
};

subtest 'References' => sub {
  my $local = MCP::Tool->new(input_schema =>
      {type => 'object', properties => {msg => {'$ref' => '#/$defs/text'}}, '$defs' => {text => {type => 'string'}}});
  is $local->validate_input({msg => 'hello'}), 1, 'local reference resolved';
  is $local->validate_input({msg => 23}),      0, 'local reference enforced';

  my $remote = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {'$ref' => 'https://example.com/schema.json'}}});
  is $remote->validate_input({msg => 'hello'}), 0, 'network reference is not dereferenced';
};

subtest 'Composition depth' => sub {
  my $tool = MCP::Tool->new(
    max_schema_depth => 3,
    input_schema     => {allOf => [{allOf => [{allOf => [{allOf => [{type => 'object'}]}]}]}]}
  );

  is $tool->validate_input({}), 0, 'schema nested too deeply';
};

subtest 'Header annotations' => sub {
  my $string = {type => 'string', 'x-mcp-header' => 'Foo'};
  my $valid  = sub ($properties, %schema) {
    MCP::Tool->new(input_schema => {type => 'object', properties => $properties, %schema})->validate_header_params;
  };

  is $valid->({}), 1, 'no annotations';
  is $valid->({a              => $string, b => {type => 'integer', 'x-mcp-header' => 'Bar'}}), 1, 'different names';
  is $valid->({a              => {type => ['boolean', 'null'], 'x-mcp-header' => 'Foo'}}),     1, 'nullable type';
  is $valid->({a              => {type => 'object', properties => {b => $string}}}),           1, 'nested property';
  is $valid->({'x-mcp-header' => {type => 'string'}}), 1, 'property with the same name';

  is $valid->({a => $string, b => {type => 'string', 'x-mcp-header' => 'foo'}}), 0, 'same name in different case';
  is $valid->({a => {type => 'string', 'x-mcp-header' => ''}}),     0, 'empty name';
  is $valid->({a => {type => 'string', 'x-mcp-header' => "a\nb"}}), 0, 'invalid name';
  is $valid->({a => {type => 'number', 'x-mcp-header' => 'Foo'}}),  0, 'number is not allowed';
  is $valid->({a => {type => ['string', 'number'], 'x-mcp-header' => 'Foo'}}), 0, 'more than one type';
  is $valid->({a => {type => 'array', items => $string}}), 0, 'array item';
  is $valid->({}, anyOf => [{properties => {a => $string}}]), 0, 'composition keyword';
};

subtest 'Output validation' => sub {
  my $tool = MCP::Tool->new(
    output_schema => {type => 'object', properties => {count => {type => 'integer'}}, required => ['count']});

  is $tool->validate_output({count => 23}),  1, 'structured content is valid';
  is $tool->validate_output({count => 'x'}), 0, 'structured content is invalid';

  my $result = $tool->structured_result({count => 23});
  is $result->{isError}, false, 'not an error';
  is_deeply $result->{structuredContent}, {count => 23}, 'structured content';

  my $invalid = $tool->structured_result({count => 'x'});
  is $invalid->{isError},           true,                                                  'is an error';
  is $invalid->{structuredContent}, undef,                                                 'no structured content';
  is $invalid->{content}[0]{text},  'Structured content does not match the output schema', 'error message';

  my $error = $tool->structured_result({reason => 'whatever'}, {is_error => 1});
  is $error->{isError}, true, 'is an error';
  is_deeply $error->{structuredContent}, {reason => 'whatever'}, 'output schema does not apply to errors';

  my $schemaless = MCP::Tool->new;
  is $schemaless->validate_output({whatever => 1}), 1, 'no output schema';
};

subtest 'Changed schema' => sub {
  my $schema = sub ($type, $header, $dialect = undef) {
    my $schema = {type => 'object', properties => {foo => {type => $type, 'x-mcp-header' => $header}}};
    $schema->{'$schema'} = $dialect if $dialect;
    return $schema;
  };
  my $check = sub ($tool, $type, $header) {
    my ($good, $bad) = $type eq 'string' ? ('bar', 23) : (23, 'bar');
    is $tool->header_params->[0]{name}, $header, 'right header';
    ok $tool->validate_input({foo => $good}),  'valid input';
    ok !$tool->validate_input({foo => $bad}),  'invalid input';
    ok $tool->validate_output({foo => $good}), 'valid output';
    ok !$tool->validate_output({foo => $bad}), 'invalid output';
  };

  my $tool = MCP::Tool->new(input_schema => $schema->('string', 'Old'), output_schema => $schema->('string', 'Old'));
  $check->($tool, 'string', 'Old');

  my $clone = $tool->clone;
  isa_ok $clone, 'MCP::Tool';
  $clone->$_($schema->('integer', 'New')) for qw(input_schema output_schema);
  $check->($clone, 'integer', 'New');
  $check->($tool,  'string',  'Old');

  $tool->$_($schema->('integer', 'New')) for qw(input_schema output_schema);
  $check->($tool, 'integer', 'New');

  $tool->$_($schema->('integer', 'New', 'https://example.com/unknown')) for qw(input_schema output_schema);
  eval { $tool->validate_input({}) };
  like $@, qr/Unsupported JSON Schema dialect/, 'new dialect is used for input';
  eval { $tool->validate_output({}) };
  like $@, qr/Unsupported JSON Schema dialect/, 'new dialect is used for output';
};

subtest 'Concurrent calls' => sub {
  my $tool = MCP::Tool->new(
    code => sub ($tool, $args) {
      return Mojo::Promise->resolve->then(sub { $tool->context->principal });
    }
  );
  my @promises = map { $tool->call({}, MCP::Server::Context->new(principal => $_)) } qw(foo bar);
  my @results;
  Mojo::Promise->all(@promises)->then(sub (@all) {
    @results = map { $_->[0]{content}[0]{text} } @all;
  })->wait;
  is_deeply \@results, ['foo', 'bar'], 'every call has its own context';
};

subtest 'Results' => sub {
  my $tool = MCP::Tool->new;
  is_deeply $tool->text_result(5), {content => [{type => 'text', text => '5'}], isError => false}, 'text';
  is_deeply $tool->audio_result('x', {is_error => 1, mime_type => 'audio/ogg'}),
    {content => [{type => 'audio', data => 'eA==', mimeType => 'audio/ogg'}], isError => true}, 'audio';

  my $annotations = {audience => ['user']};
  is_deeply $tool->image_result('x', {annotations => $annotations, mime_type => 'image/gif'}),
    {
    content => [{type => 'image', data => 'eA==', mimeType => 'image/gif', annotations => $annotations}],
    isError => false
    },
    'image';

  my $options = {annotations => $annotations, description => 'Foo', mime_type => 'text/html', name => 'foo'};
  my $link    = {type => 'resource_link', uri => 'file:///a', name => 'foo', description => 'Foo'};
  is_deeply $tool->resource_link_result('file:///a', $options),
    {content => [{%$link, annotations => $annotations, mimeType => 'text/html'}], isError => false}, 'resource link';

  my $resource = {uri => 'file:///a', mimeType => 'text/plain', text => 'x'};
  is_deeply $tool->resource_result('file:///a', 'x'),
    {content => [{type => 'resource', resource => $resource}], isError => false}, 'text resource';

  $resource = {uri => 'file:///a', mimeType => 'application/octet-stream', blob => '/w=='};
  is_deeply $tool->resource_result('file:///a', "\xff", {annotations => $annotations, binary => 1, is_error => 1}),
    {content => [{type => 'resource', resource => $resource, annotations => $annotations}], isError => true},
    'binary resource';
  is $tool->resource_result('file:///a', 'x', {mime_type => 'text/html'})->{content}[0]{resource}{mimeType},
    'text/html', 'custom MIME type';

  is_deeply $tool->$_('x', {annotations => $annotations})->{content}[0]{annotations}, $annotations, "annotations for $_"
    for qw(audio_result text_result);
  is_deeply $tool->structured_result({}, {annotations => $annotations})->{content}[0]{annotations}, $annotations,
    'annotations for structured_result';
};

subtest 'Invalid options' => sub {
  my $tool = MCP::Tool->new;
  for my $name (qw(audio_result image_result resource_link_result structured_result text_result)) {
    eval { $tool->$name('x', 1) };
    like $@, qr/^Options have to be a hash reference.* at \Q@{[__FILE__]}\E/, "right error from $name";
  }
  ok !eval { $tool->resource_result('file:///a', 'x', 1); 1 }, 'error from resource_result';
  ok !eval { $tool->image_result('x', {}, 1);             1 }, 'too many arguments';
};

subtest 'Plain data' => sub {
  my $call = sub ($value, %args) {
    return MCP::Tool->new(%args, code => sub ($tool, $args) {$value})->call({}, MCP::Server::Context->new);
  };
  my $text = sub (@args) { $call->(@args)->{content}[0]{text} };
  is $text->({name => '♥', list => [1, 2]}), '{"list":[1,2],"name":"♥"}', 'hash';
  is $text->([{a => 1}]),                    '[{"a":1}]',                 'array';
  is $text->({content => 'x'}),              '{"content":"x"}',           'hash that looks like a result';
  is $text->(Mojo::Collection->new(1, 2)),   '[1,2]',                     'object with JSON representation';
  is $text->(Mojo::ByteStream->new('test')), 'test',                      'other object';
  is $text->(23),                            '23',                        'number';
  is $text->(undef),                         '',                          'nothing';

  my $result = $call->(my $custom = {content => []});
  is $result, $custom, 'results are not changed';

  my %schema = (output_schema => {type => 'object', properties => {count => {type => 'integer'}}});
  is_deeply $call->({count => 23}, %schema)->{structuredContent}, {count => 23}, 'structured content';
  is $text->({count => 23}, %schema),             '{"count":23}', 'also as text';
  is $call->({count => 'x'}, %schema)->{isError}, true,           'does not match the schema';
  is_deeply $call->([1], output_schema => {type => 'array'})->{structuredContent}, [1], 'array';
};

done_testing;
