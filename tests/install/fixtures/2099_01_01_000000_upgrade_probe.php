<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;

/**
 * A migration that only the install tests have. They copy it into an extracted release, under any name of
 * this form: the part after the date becomes the name of the table. It creates that table, and then does what
 * the file "probe" says, if there is one: "sleep" for ten minutes, or "fail".
 */
return new class extends Migration
{
    private const INSTRUCTIONS = '/var/lib/emailsquire-install-test/probe';

    public function up(): void
    {
        Schema::create(substr(basename(__FILE__, '.php'), strlen('2099_01_01_000000_')), function (Blueprint $table): void {
            $table->id();
        });

        $instruction = is_file(self::INSTRUCTIONS) ? trim((string) file_get_contents(self::INSTRUCTIONS)) : '';
        if ($instruction === 'sleep') {
            DB::select('SELECT SLEEP(600)');
        }
        if ($instruction === 'fail') {
            throw new RuntimeException('The probe was told to fail.');
        }
    }
};
