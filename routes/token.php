<?php

use App\Http\Controllers\Token\SelfController;
use Illuminate\Support\Facades\Route;

// Mounted under /api/v1/token by routes/api.php, behind auth:token: no session, cookie or CSRF. `self`
// needs no ability; every other route names one with token-can:<ability>.
Route::get('self', SelfController::class);
