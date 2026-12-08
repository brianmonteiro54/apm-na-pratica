"""Fábrica do catálogo."""

from flask import Flask


def criar_app():
    app = Flask(__name__)

    from .rotas import bp
    app.register_blueprint(bp)

    return app
